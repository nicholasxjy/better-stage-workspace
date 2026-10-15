import CoreGraphics

/// The tiled windows of one workspace as columns on a strip that scrolls sideways, like niri:
/// each column stacks its windows top to bottom at equal heights, and the viewport shows one
/// window area's width of the strip.
///
/// Column widths and the scroll offset are shares of the window area's width plus one inner gap,
/// so two columns of width ½ fill the area exactly and moving to another display or changing gaps
/// never reshapes the strip.
public struct ScrollColumns: Equatable, Sendable, Codable {
    public struct Column: Equatable, Sendable, Codable {
        /// Top to bottom.
        public internal(set) var windows: [WindowID]
        public internal(set) var width: Double
    }

    public static let widthRange = 0.1...1.0
    public static let defaultWidth = 0.5
    /// Widths `cycleWidth` steps through, niri's preset column widths.
    public static let presetWidths = [1.0 / 3, 0.5, 2.0 / 3]
    /// Shares closer than this are equal; they are sums of thirds and halves.
    private static let epsilon = 1e-6

    /// Left to right.
    public private(set) var columns: [Column] = []
    /// Left edge of the viewport, measured from the left edge of the first column.
    public private(set) var offset: Double = 0

    public init() {}

    public var isEmpty: Bool { columns.isEmpty }

    /// Column by column, each top to bottom.
    public var windows: [WindowID] { columns.flatMap(\.windows) }

    public func contains(_ id: WindowID) -> Bool { position(of: id) != nil }

    public func position(of id: WindowID) -> (column: Int, row: Int)? {
        for (c, column) in columns.enumerated() {
            if let row = column.windows.firstIndex(of: id) { return (c, row) }
        }
        return nil
    }

    /// Frames with the viewport on `area`. Columns scrolled out of view lie beside it.
    public func frames(in area: CGRect, gap: CGFloat) -> [WindowID: CGRect] {
        let unit = area.width + gap
        var frames: [WindowID: CGRect] = [:]
        var start = -offset
        for column in columns {
            let x = area.minX + CGFloat(start) * unit
            let width = max(0, CGFloat(column.width) * unit - gap)
            let count = CGFloat(column.windows.count)
            let height = max(0, (area.height - gap * (count - 1)) / count)
            for (row, id) in column.windows.enumerated() {
                frames[id] = CGRect(x: x, y: area.minY + CGFloat(row) * (height + gap), width: width, height: height)
            }
            start += column.width
        }
        return frames
    }

    // MARK: Membership

    /// Adds the window in a column of its own right of `neighbor`'s column, or at the end.
    public mutating func insert(_ id: WindowID, after neighbor: WindowID?) {
        guard !contains(id) else { return }
        let index = neighbor.flatMap(position(of:)).map { $0.column + 1 } ?? columns.count
        insertColumn(Column(windows: [id], width: Self.defaultWidth), at: index)
    }

    /// Removes a window; a column left empty closes. What is in view stays where it is.
    public mutating func remove(_ id: WindowID) {
        guard let (c, row) = position(of: id) else { return }
        if columns[c].windows.count > 1 {
            columns[c].windows.remove(at: row)
        } else {
            removeColumn(at: c)
        }
    }

    /// Exchanges two windows wherever they are.
    public mutating func swap(_ a: WindowID, _ b: WindowID) {
        guard let pa = position(of: a), let pb = position(of: b) else { return }
        columns[pa.column].windows[pa.row] = b
        columns[pb.column].windows[pb.row] = a
    }

    /// Drops windows that are not in `ids`, closing columns left empty.
    public mutating func prune(keeping ids: Set<WindowID>) {
        for id in windows where !ids.contains(id) { remove(id) }
    }

    // MARK: Arrangement

    /// Moves the window's column one place left (-1) or right (+1).
    @discardableResult
    public mutating func moveColumn(of id: WindowID, by step: Int) -> Bool {
        guard let (c, _) = position(of: id), columns.indices.contains(c + step) else { return false }
        columns.swapAt(c, c + step)
        return true
    }

    /// Moves the window one place up (-1) or down (+1) inside its column.
    @discardableResult
    public mutating func moveInColumn(_ id: WindowID, by step: Int) -> Bool {
        guard let (c, row) = position(of: id), columns[c].windows.indices.contains(row + step) else { return false }
        columns[c].windows.swapAt(row, row + step)
        return true
    }

    /// niri's consume-or-expel toward one side (-1 left, +1 right): a window sharing its column
    /// leaves it for a new column of the same width on that side; a window alone in its column
    /// joins the bottom of the neighbouring column on that side.
    @discardableResult
    public mutating func consumeOrExpel(_ id: WindowID, toward step: Int) -> Bool {
        guard let (c, row) = position(of: id) else { return false }
        if columns[c].windows.count > 1 {
            columns[c].windows.remove(at: row)
            insertColumn(Column(windows: [id], width: columns[c].width), at: step < 0 ? c : c + 1)
            return true
        }
        guard columns.indices.contains(c + step) else { return false }
        columns[c + step].windows.append(id)
        removeColumn(at: c)
        return true
    }

    /// Sets the width of the window's column. With `keepingRightEdge` the viewport follows, so
    /// the column grows or shrinks on its left side, as when its left edge is dragged.
    @discardableResult
    public mutating func setWidth(of id: WindowID, to width: Double, keepingRightEdge: Bool = false) -> Bool {
        guard let (c, _) = position(of: id) else { return false }
        let updated = min(max(width, Self.widthRange.lowerBound), Self.widthRange.upperBound)
        guard abs(updated - columns[c].width) > Self.epsilon else { return false }
        if keepingRightEdge { offset += updated - columns[c].width }
        columns[c].width = updated
        clampOffset()
        return true
    }

    /// Grows (positive delta) or shrinks the window's column.
    @discardableResult
    public mutating func adjustWidth(of id: WindowID, by delta: Double) -> Bool {
        guard let (c, _) = position(of: id) else { return false }
        return setWidth(of: id, to: columns[c].width + delta)
    }

    /// Gives the window's column the next preset width, after the largest the smallest.
    @discardableResult
    public mutating func cycleWidth(of id: WindowID) -> Bool {
        guard let (c, _) = position(of: id) else { return false }
        let current = columns[c].width
        let next = Self.presetWidths.first { $0 > current + Self.epsilon } ?? Self.presetWidths[0]
        return setWidth(of: id, to: next)
    }

    /// Every column back to the default width.
    public mutating func balance() {
        for c in columns.indices { columns[c].width = Self.defaultWidth }
        clampOffset()
    }

    // MARK: Viewport

    /// Scrolls as little as possible to bring the window's whole column into view.
    @discardableResult
    public mutating func reveal(_ id: WindowID) -> Bool {
        guard let (c, _) = position(of: id) else { return false }
        let before = offset
        let start = start(of: c), end = start + columns[c].width
        if start < offset {
            offset = start
        } else if end > offset + 1 {
            offset = end - 1
        }
        clampOffset()
        return abs(offset - before) > Self.epsilon
    }

    /// The window to focus in a direction: the neighbouring column's most recently focused window
    /// (else the one in the same row), or the window above or below in the same column.
    public func neighbor(of id: WindowID, toward direction: Direction, recentFirst: [WindowID] = []) -> WindowID? {
        guard let (c, row) = position(of: id) else { return nil }
        switch direction {
        case .up, .down:
            let windows = columns[c].windows
            let target = row + (direction == .up ? -1 : 1)
            return windows.indices.contains(target) ? windows[target] : nil
        case .left, .right:
            let target = c + (direction == .left ? -1 : 1)
            guard columns.indices.contains(target) else { return nil }
            let windows = columns[target].windows
            return recentFirst.first(where: windows.contains) ?? windows[min(row, windows.count - 1)]
        }
    }

    // MARK: Helpers

    private func start(of column: Int) -> Double {
        columns[..<column].reduce(0) { $0 + $1.width }
    }

    /// A column inserted left of the view pushes the view along, so nothing in view moves.
    private mutating func insertColumn(_ column: Column, at index: Int) {
        if start(of: index) < offset - Self.epsilon { offset += column.width }
        columns.insert(column, at: index)
        clampOffset()
    }

    private mutating func removeColumn(at index: Int) {
        let width = columns[index].width
        if start(of: index) + width <= offset + Self.epsilon { offset -= width }
        columns.remove(at: index)
        clampOffset()
    }

    /// Keeps the strip from scrolling past either end: never empty space left of the first column,
    /// nor right of the last one once the strip is wider than the view.
    private mutating func clampOffset() {
        let total = columns.reduce(0) { $0 + $1.width }
        offset = min(max(offset, 0), max(total - 1, 0))
    }
}
