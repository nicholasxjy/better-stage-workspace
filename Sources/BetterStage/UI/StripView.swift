import AppKit
import SwiftUI
import WorkspaceCore

enum StripMotion {
    /// Primary motion: the active ring and index pill glide with a light, critically-tuned spring.
    static let select = Animation.spring(response: 0.34, dampingFraction: 0.84)
    static let hover = Animation.snappy(duration: 0.18)
    static let reduced = Animation.easeInOut(duration: 0.14)
}

/// The floating Liquid Glass sidebar of one display: one live card per workspace.
struct StripView: View {
    let model: StripModel
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var vertical: Bool { model.position != .top }

    var body: some View {
        let outer = vertical ? AnyLayout(VStackLayout(spacing: 10)) : AnyLayout(HStackLayout(spacing: 10))
        outer {
            cards
            if let notice = model.notice {
                NoticeView(notice: notice) { model.onNoticeAction($0) }
                    .transition(.blurReplace)
            }
        }
        .padding(StripMetrics.padding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: vertical ? .top : .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: StripMetrics.cornerRadius))
        .animation(reduceMotion ? StripMotion.reduced : StripMotion.select, value: model.notice)
    }

    private var cards: some View {
        ScrollViewReader { proxy in
            ScrollView(vertical ? .vertical : .horizontal) {
                if vertical {
                    LazyVStack(spacing: StripMetrics.cardSpacing) { cardList }
                        .padding(StripMetrics.ringRoom)
                } else {
                    LazyHStack(spacing: StripMetrics.cardSpacing) { cardList }
                        .padding(StripMetrics.ringRoom)
                }
            }
            .scrollIndicators(.never)
            .scrollClipDisabled(false)
            .onChange(of: model.activeID) { _, id in
                guard let id else { return }
                withAnimation(reduceMotion ? StripMotion.reduced : StripMotion.select) {
                    proxy.scrollTo(id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private var cardList: some View {
        ForEach(model.cards) { card in
            WorkspaceCardView(card: card, isActive: card.id == model.activeID, model: model, namespace: selection)
                .id(card.id)
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    model.setCard(card.id, visible: visible)
                }
        }
    }
}

struct WorkspaceCardView: View {
    let card: CardModel
    let isActive: Bool
    let model: StripModel
    let namespace: Namespace.ID
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            model.onSelect(card.id)
        } label: {
            VStack(alignment: .leading, spacing: StripMetrics.labelSpacing) {
                preview
                label
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle(scale: 0.97))
        .onHover { inside in
            withAnimation(reduceMotion ? StripMotion.reduced : StripMotion.hover) { hovering = inside }
        }
        .contextMenu {
            Button("将当前窗口移到此工作区") { model.onMoveFocusedWindow(card.id) }
            Button("将当前工作区移到下一显示器") { model.onMoveWorkspaceToNextDisplay() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: StripMetrics.cardCorner, style: .continuous)
    }

    private var preview: some View {
        PreviewCanvas(slots: card.slots, hub: model.hub, wallpaper: model.wallpaper, icon: model.icon)
            .frame(width: model.previewSize.width, height: model.previewSize.height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
            .background {
                // Shadow drawn from a static shape so live frames never trigger offscreen passes.
                shape
                    .fill(.black.opacity(0.35))
                    .shadow(color: .black.opacity(hovering ? 0.32 : 0.18), radius: hovering ? 10 : 4, y: hovering ? 5 : 2)
            }
            .overlay {
                if isActive {
                    RoundedRectangle(cornerRadius: StripMetrics.cardCorner + 3.5, style: .continuous)
                        .strokeBorder(Color.accentColor, lineWidth: 2.5)
                        .padding(-3.5)
                        .shadow(color: .accentColor.opacity(0.5), radius: 6)
                        .matchedGeometryEffect(id: "card-ring", in: namespace)
                }
            }
            .scaleEffect(hovering && !isActive ? 1.025 : 1, anchor: .center)
            .opacity(isActive || hovering ? 1 : 0.92)
    }

    private var label: some View {
        HStack(spacing: 6) {
            Text(card.index, format: .number)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(isActive ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                .frame(minWidth: 18, minHeight: 18)
                .background {
                    Circle().fill(isActive ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.primary.opacity(0.09)))
                }
            Text(card.name ?? String(card.index))
                .font(.system(size: 12, weight: isActive ? .semibold : .medium))
                .foregroundStyle(card.name == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 2)
            LayoutBadge(layout: card.layout)
        }
        .frame(width: model.previewSize.width, height: StripMetrics.labelHeight)
        .contentTransition(.opacity)
    }

    private var windowCountText: String {
        card.slots.isEmpty ? "空" : "\(card.slots.count) 个窗口"
    }

    private var accessibilityText: String {
        let title = card.name ?? "工作区 \(card.index)"
        return "\(title)，\(card.layout.title)，\(windowCountText)\(isActive ? "，当前" : "")"
    }
}

extension LayoutMode {
    /// Name shown in the sidebar and the menu bar.
    var title: String {
        switch self {
        case .bsp: "BSP"
        case .scroll: "滚动"
        case .float: "浮动"
        }
    }

    var symbolName: String {
        switch self {
        case .bsp: "rectangle.split.2x1"
        case .scroll: "rectangle.split.3x1"
        case .float: "square.on.square"
        }
    }
}

/// Small glyph and name of a workspace's layout mode.
private struct LayoutBadge: View {
    let layout: LayoutMode

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: layout.symbolName)
                .font(.system(size: 9.5, weight: .semibold))
            Text(layout.title)
                .font(.system(size: 10.5, weight: .medium))
        }
        .foregroundStyle(.secondary)
        .contentTransition(.symbolEffect(.replace))
    }
}

private struct NoticeView: View {
    let notice: StripNotice
    let perform: (NoticeAction) -> Void

    var body: some View {
        Button {
            if let action = notice.action { perform(action) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: notice.symbol).foregroundStyle(.orange)
                Text(notice.text)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 11, weight: .medium))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.primary.opacity(0.06)))
        }
        .buttonStyle(PressableStyle(scale: 0.98))
    }
}

/// Immediate, springy press feedback without the default highlight flash.
struct PressableStyle: ButtonStyle {
    var scale: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.spring(response: 0.22, dampingFraction: 0.7), value: configuration.isPressed)
    }
}
