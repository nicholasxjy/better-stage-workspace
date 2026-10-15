import CoreGraphics
import Foundation
import Testing
@testable import WorkspaceCore

private func w(_ n: UInt32) -> WindowID { WindowID(n) }

/// With an 8 pt gap a share of the width is 1008 pt: a column of width ½ is 496 pt wide.
private let area = CGRect(x: 0, y: 0, width: 1000, height: 600)
private let gap: CGFloat = 8

/// Columns 1 | 2 | 3, each in a column of its own and of the default width.
private func threeColumns() -> ScrollColumns {
    var columns = ScrollColumns()
    columns.insert(w(1), after: nil)
    columns.insert(w(2), after: w(1))
    columns.insert(w(3), after: w(2))
    return columns
}

@Suite("Scroll columns")
struct ScrollColumnsTests {
    @Test func columnsLineUpLeftToRightAndStackTheirWindows() {
        var columns = threeColumns()
        #expect(columns.windows == [w(1), w(2), w(3)])
        let frames = columns.frames(in: area, gap: gap)
        #expect(frames[w(1)] == CGRect(x: 0, y: 0, width: 496, height: 600))
        #expect(frames[w(2)] == CGRect(x: 504, y: 0, width: 496, height: 600))
        #expect(frames[w(3)] == CGRect(x: 1008, y: 0, width: 496, height: 600))

        #expect(columns.consumeOrExpel(w(3), toward: -1) == true)
        let stacked = columns.frames(in: area, gap: gap)
        #expect(stacked[w(2)] == CGRect(x: 504, y: 0, width: 496, height: 296))
        #expect(stacked[w(3)] == CGRect(x: 504, y: 304, width: 496, height: 296))
    }

    @Test func newColumnsGoRightOfTheirNeighbour() {
        var columns = threeColumns()
        columns.insert(w(4), after: w(1))
        #expect(columns.windows == [w(1), w(4), w(2), w(3)])
        columns.insert(w(5), after: nil)
        #expect(columns.windows.last == w(5))
    }

    @Test func revealScrollsAsLittleAsPossible() {
        var columns = threeColumns()
        #expect(columns.reveal(w(2)) == false)
        #expect(columns.reveal(w(3)) == true)
        #expect(columns.offset == 0.5)
        #expect(columns.frames(in: area, gap: gap)[w(3)] == CGRect(x: 504, y: 0, width: 496, height: 600))
        // Column 2 is already in view at the left edge.
        #expect(columns.reveal(w(2)) == false)
        #expect(columns.reveal(w(1)) == true)
        #expect(columns.offset == 0)
    }

    @Test func theViewNeverScrollsPastEitherEnd() {
        var columns = threeColumns()
        columns.reveal(w(3))
        columns.remove(w(3))
        #expect(columns.offset == 0)
        // A strip narrower than the view starts at its left edge.
        columns.remove(w(2))
        #expect(columns.offset == 0)
        #expect(columns.frames(in: area, gap: gap)[w(1)]?.minX == 0)
    }

    @Test func columnsOpeningOrClosingLeftOfTheViewDoNotMoveIt() {
        var columns = threeColumns()
        columns.insert(w(4), after: w(3))
        columns.reveal(w(4))
        let before = columns.frames(in: area, gap: gap)
        #expect(before[w(3)]?.minX == 0)
        columns.remove(w(1))
        #expect(columns.frames(in: area, gap: gap)[w(3)] == before[w(3)])
        columns.insert(w(5), after: nil)
        columns.moveColumn(of: w(5), by: -1)
        columns.moveColumn(of: w(5), by: -1)
        columns.moveColumn(of: w(5), by: -1)
        #expect(columns.windows == [w(5), w(2), w(3), w(4)])
    }

    @Test func consumeOrExpelMovesBetweenColumns() {
        var columns = threeColumns()
        // Alone in its column: joins the neighbour.
        #expect(columns.consumeOrExpel(w(2), toward: 1) == true)
        #expect(columns.columns.map(\.windows) == [[w(1)], [w(3), w(2)]])
        // Sharing a column: leaves it on that side.
        #expect(columns.consumeOrExpel(w(2), toward: -1) == true)
        #expect(columns.columns.map(\.windows) == [[w(1)], [w(2)], [w(3)]])
        // Nothing beyond the ends.
        #expect(columns.consumeOrExpel(w(1), toward: -1) == false)
    }

    @Test func movingWindowsAndColumns() {
        var columns = threeColumns()
        #expect(columns.moveColumn(of: w(1), by: 1) == true)
        #expect(columns.windows == [w(2), w(1), w(3)])
        #expect(columns.moveColumn(of: w(3), by: 1) == false)
        columns.consumeOrExpel(w(3), toward: -1)
        #expect(columns.moveInColumn(w(3), by: -1) == true)
        #expect(columns.columns[1].windows == [w(3), w(1)])
        #expect(columns.moveInColumn(w(3), by: -1) == false)
    }

    @Test func widthsCycleThroughPresetsAndStayInRange() {
        var columns = threeColumns()
        #expect(columns.cycleWidth(of: w(1)) == true)
        #expect(columns.columns[0].width == 2.0 / 3)
        columns.cycleWidth(of: w(1))
        #expect(columns.columns[0].width == 1.0 / 3)
        for _ in 0..<20 { columns.adjustWidth(of: w(1), by: 0.1) }
        #expect(columns.columns[0].width == 1)
        #expect(columns.adjustWidth(of: w(1), by: 0.1) == false)
        #expect(columns.frames(in: area, gap: gap)[w(1)]?.width == area.width)
        columns.balance()
        #expect(columns.columns.allSatisfy { $0.width == ScrollColumns.defaultWidth })
    }

    @Test func draggingTheLeftEdgeKeepsTheRightEdgeInPlace() {
        var columns = threeColumns()
        columns.reveal(w(3))
        let before = columns.frames(in: area, gap: gap)[w(3)]!
        #expect(columns.setWidth(of: w(3), to: 0.75, keepingRightEdge: true) == true)
        let after = columns.frames(in: area, gap: gap)[w(3)]!
        #expect(abs(after.maxX - before.maxX) < 0.001)
        #expect(after.width > before.width)
    }

    @Test func neighboursPreferTheMostRecentlyFocusedWindowOfAColumn() {
        var columns = threeColumns()
        columns.consumeOrExpel(w(3), toward: -1)
        #expect(columns.neighbor(of: w(1), toward: .right) == w(2))
        #expect(columns.neighbor(of: w(1), toward: .right, recentFirst: [w(3), w(2)]) == w(3))
        #expect(columns.neighbor(of: w(3), toward: .up) == w(2))
        #expect(columns.neighbor(of: w(3), toward: .down) == nil)
        #expect(columns.neighbor(of: w(1), toward: .left) == nil)
    }

    @Test func pruneAndSwap() {
        var columns = threeColumns()
        columns.swap(w(1), w(3))
        #expect(columns.windows == [w(3), w(2), w(1)])
        columns.prune(keeping: [w(1), w(3)])
        #expect(columns.windows == [w(3), w(1)])
    }

    @Test func roundTripsThroughJSON() throws {
        var columns = threeColumns()
        columns.cycleWidth(of: w(2))
        columns.reveal(w(3))
        let data = try JSONEncoder().encode(columns)
        #expect(try JSONDecoder().decode(ScrollColumns.self, from: data) == columns)
    }
}
