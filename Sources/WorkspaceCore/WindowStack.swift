import CoreGraphics

/// The tiled windows of one workspace as a deck of cards: the front window fills the window area
/// below a band where the edges of the next cards peek out, and the others wait parked. Flipping
/// turns the deck round like a carousel, so flipping on in one direction visits every window.
public struct WindowStack: Equatable, Sendable, Codable {
    /// Cards whose edges peek out above the front window; deeper ones are only counted.
    public static let peekingCards = 3
    /// Height of the edge each peeking card shows.
    public static let peekHeight: CGFloat = 30

    /// Front first, then the cards behind it in order.
    public private(set) var windows: [WindowID] = []

    public init() {}

    public var isEmpty: Bool { windows.isEmpty }
    public var front: WindowID? { windows.first }
    public func contains(_ id: WindowID) -> Bool { windows.contains(id) }

    /// The cards peeking out behind the front window, nearest first.
    public var peeking: ArraySlice<WindowID> { windows.dropFirst().prefix(Self.peekingCards) }

    /// Cards behind the peeking ones.
    public var hiddenCount: Int { max(windows.count - 1 - Self.peekingCards, 0) }

    /// Where the peeking cards show their edges, above the front window; nil with a single card.
    public func band(in area: CGRect) -> CGRect? {
        guard !peeking.isEmpty else { return nil }
        return CGRect(x: area.minX, y: area.minY, width: area.width, height: CGFloat(peeking.count) * Self.peekHeight)
    }

    /// Every card has the front window's frame: the cards behind it are parked, and take that
    /// frame as they come to the front.
    public func frames(in area: CGRect, gap: CGFloat) -> [WindowID: CGRect] {
        var front = area
        if let band = band(in: area) {
            let top = band.maxY + gap
            front = CGRect(x: area.minX, y: top, width: area.width, height: max(0, area.maxY - top))
        }
        return Dictionary(uniqueKeysWithValues: windows.map { ($0, front) })
    }

    // MARK: Membership

    /// A new card goes on top.
    public mutating func insert(_ id: WindowID) {
        guard !contains(id) else { return }
        windows.insert(id, at: 0)
    }

    public mutating func remove(_ id: WindowID) {
        windows.removeAll { $0 == id }
    }

    public mutating func swap(_ a: WindowID, _ b: WindowID) {
        guard let i = windows.firstIndex(of: a), let j = windows.firstIndex(of: b) else { return }
        windows.swapAt(i, j)
    }

    public mutating func prune(keeping ids: Set<WindowID>) {
        windows.removeAll { !ids.contains($0) }
    }

    // MARK: Flipping

    /// Turns the deck until the window is in front; the cards keep their order round the deck.
    @discardableResult
    public mutating func bringToFront(_ id: WindowID) -> Bool {
        guard let i = windows.firstIndex(of: id), i > 0 else { return false }
        windows = Array(windows[i...] + windows[..<i])
        return true
    }

    /// Flips forward (+1: the nearest card comes to the front, the front card goes to the back) or
    /// back (-1: the last card comes to the front). Returns the new front card.
    public mutating func flip(by step: Int) -> WindowID? {
        guard windows.count > 1 else { return nil }
        let target = windows[(step % windows.count + windows.count) % windows.count]
        bringToFront(target)
        return target
    }
}
