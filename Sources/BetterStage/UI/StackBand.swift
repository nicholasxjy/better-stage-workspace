import AppKit
import Observation
import SwiftUI
import WorkspaceCore

/// One card peeking out behind the front window of a stack-layout workspace.
struct StackCardModel: Identifiable, Equatable {
    let id: WindowID
    var icon: CGImage?
    var app: String
    var title: String?
}

@MainActor
@Observable
final class StackBandModel {
    /// Nearest first.
    var cards: [StackCardModel] = []
    /// Cards behind the peeking ones.
    var hidden = 0
    /// The shortcut that flips the nearest card to the front, shown on it.
    var flipHint: String?

    @ObservationIgnored var onSelect: (WindowID) -> Void = { _ in }

    func update(cards: [StackCardModel], hidden: Int, flipHint: String?) {
        guard self.cards != cards || self.hidden != hidden || self.flipHint != flipHint else { return }
        withAnimation(StripMotion.select) {
            self.cards = cards
            self.hidden = hidden
            self.flipHint = flipHint
        }
    }
}

/// The edges of the next cards of a stack, above its front window: each one a little narrower
/// and higher than the one in front of it, as a deck seen from the front. A click brings that
/// card to the front.
struct StackBandView: View {
    let model: StackBandModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                // Deepest first, so nearer cards cover the lower part of the ones behind.
                ForEach(Array(model.cards.enumerated()).reversed(), id: \.element.id) { offset, card in
                    StackCardView(card: card, depth: offset + 1, isNearest: offset == 0,
                                  isDeepest: offset == model.cards.count - 1, hidden: model.hidden,
                                  flipHint: model.flipHint) {
                        model.onSelect(card.id)
                    }
                    .frame(width: max(0, geometry.size.width - 2 * StackCardView.inset(depth: offset + 1)),
                           height: CGFloat(offset + 1) * WindowStack.peekHeight)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottom)
        }
        .animation(reduceMotion ? StripMotion.reduced : StripMotion.select, value: model.cards)
    }
}

private struct StackCardView: View {
    let card: StackCardModel
    let depth: Int
    let isNearest: Bool
    let isDeepest: Bool
    let hidden: Int
    let flipHint: String?
    let select: () -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Each card is this much narrower on both sides than the one in front of it.
    static func inset(depth: Int) -> CGFloat { CGFloat(depth) * 14 }

    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(topLeadingRadius: 12, topTrailingRadius: 12, style: .continuous)
    }

    var body: some View {
        Button(action: select) {
            VStack(spacing: 0) {
                edge
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background {
                shape.fill(.regularMaterial)
                // Deeper cards sit further back in the shade.
                shape.fill(.black.opacity(hovering ? 0 : 0.06 * Double(depth - 1)))
            }
            .overlay { shape.strokeBorder(.white.opacity(hovering ? 0.3 : 0.14), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.18), radius: 3, y: -1)
            .contentShape(shape)
        }
        .buttonStyle(PressableStyle(scale: 0.985))
        .onHover { inside in
            withAnimation(reduceMotion ? StripMotion.reduced : StripMotion.hover) { hovering = inside }
        }
        .help(card.title.map { "\(card.app) — \($0)" } ?? card.app)
        .accessibilityLabel("\(card.app)\(card.title.map { "，\($0)" } ?? "")，层叠中的第 \(depth + 1) 个窗口")
        .accessibilityAddTraits(.isButton)
    }

    /// What shows of the card: its app and title.
    private var edge: some View {
        HStack(spacing: 7) {
            if let icon = card.icon {
                Image(decorative: icon, scale: 4).resizable().frame(width: 16, height: 16)
            }
            Text(card.app)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .layoutPriority(1)
            if let title = card.title, !title.isEmpty, title != card.app {
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if isDeepest, hidden > 0 {
                Text("+\(hidden)")
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(.primary.opacity(0.08), in: Capsule())
            }
            if isNearest, let flipHint {
                Text(flipHint)
                    .font(.system(size: 10.5, weight: .medium, design: .rounded))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: WindowStack.peekHeight)
        .opacity(hovering || isNearest ? 1 : 0.85 - 0.1 * Double(depth - 2))
    }
}

/// The band of one display. A borderless, non-activating panel at normal window level: no tiled
/// window reaches into the band, and floating windows dragged over it stay above it.
@MainActor
final class StackBandController {
    let model = StackBandModel()
    private let panel = StripPanel()
    private var shownFrame: CGRect?

    init() {
        panel.level = .normal
        let host = FirstMouseHostingView(rootView: StackBandView(model: model))
        host.sizingOptions = []
        panel.contentView = host
    }

    /// `frame` is in AX coordinates.
    func show(_ frame: CGRect) {
        let target = ScreenSpace.toCocoa(frame)
        if panel.frame != target { panel.setFrame(target, display: true) }
        guard shownFrame == nil else {
            shownFrame = frame
            return
        }
        shownFrame = frame
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.2
            panel.animator().alphaValue = 1
        }
    }

    func hide() {
        guard shownFrame != nil else { return }
        shownFrame = nil
        panel.orderOut(nil)
    }
}
