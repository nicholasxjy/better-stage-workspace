import CoreGraphics
import Foundation
import Testing
@testable import WorkspaceCore

private func window(_ id: UInt32, pid: Int32 = 100, resizable: Bool = true,
                    frame: CGRect = CGRect(x: 400, y: 100, width: 600, height: 400)) -> WindowDescriptor {
    WindowDescriptor(id: WindowID(id), pid: pid, bundleID: "com.example.editor", frame: frame, isResizable: resizable)
}

private func w(_ n: UInt32) -> WindowID { WindowID(n) }

/// Window area of the laptop: visible (0, 30, 1600, 970) minus the 212 pt strip and 12 pt outer gaps.
private let area = CGRect(x: 236, y: 42, width: 1352, height: 946)
/// Columns of the default width ½ with the default 8 pt inner gap.
private let leftHalf = CGRect(x: 236, y: 42, width: 672, height: 946)
private let rightHalf = CGRect(x: 916, y: 42, width: 672, height: 946)

/// "代码" in scroll layout, active on the laptop, with windows opened and focused in order:
/// each opens in a new column right of the focused one.
private func scrolling(_ count: UInt32, displays: [DisplayInfo] = [Fixtures.laptop, Fixtures.external]) throws -> WorkspaceState {
    var state = try Fixtures.threeWorkspaces(displays: displays, layout: "scroll")
    _ = state.noteFocusedDisplay(1)
    for id in 1...count {
        _ = state.assignNewWindow(window(id), now: Fixtures.t0)
        _ = state.noteFocus(w(id), now: Fixtures.t0)
    }
    return state
}

private func columns(_ state: WorkspaceState) -> [[WindowID]] {
    state.workspace(state.id("代码"))?.columns.columns.map(\.windows) ?? []
}

@Suite("Scroll layout")
struct ScrollLayoutTests {
    @Test func newWindowsOpenInColumnsAndTheViewFollowsThem() throws {
        let state = try scrolling(3)
        #expect(columns(state) == [[w(1)], [w(2)], [w(3)]])
        #expect(state.placedFrame(of: w(2)) == leftHalf)
        #expect(state.placedFrame(of: w(3)) == rightHalf)
        // Column 1 is scrolled out to the left and parked.
        #expect(!state.isVisible(w(1)))
        #expect(state.isVisible(w(2)) && state.isVisible(w(3)))
        #expect(state.isTiled(w(1)))
    }

    @Test func aNewWindowOpensRightOfTheFocusedColumn() throws {
        var state = try scrolling(3)
        _ = state.perform(.focus(.left), now: Fixtures.t0)
        _ = state.assignNewWindow(window(4), now: Fixtures.t0)
        #expect(columns(state) == [[w(1)], [w(2)], [w(4)], [w(3)]])
        #expect(state.placedFrame(of: w(4)) == rightHalf)
    }

    @Test func focusMovesAlongColumnsAndScrolls() throws {
        var state = try scrolling(3)
        let inView = state.perform(.focus(.left), now: Fixtures.t0)
        #expect(inView.focusWindow == w(2))
        #expect(!inView.layoutChanged)

        let scrolled = state.perform(.focus(.left), now: Fixtures.t0)
        #expect(scrolled.focusWindow == w(1))
        #expect(scrolled.layoutChanged)
        #expect(state.placedFrame(of: w(1)) == leftHalf)
        #expect(!state.isVisible(w(3)))
        #expect(state.perform(.focus(.left), now: Fixtures.t0) == .none)
    }

    @Test func focusFromTheSystemScrollsTheWindowIntoView() throws {
        var state = try scrolling(3)
        let transition = state.noteFocus(w(1), now: Fixtures.t0)
        #expect(transition.layoutChanged)
        #expect(state.isVisible(w(1)))
        #expect(!state.isVisible(w(3)))
    }

    @Test func closingAWindowFillsTheView() throws {
        var state = try scrolling(3)
        _ = state.removeWindow(w(3), now: Fixtures.t0)
        #expect(state.focusedWindow == w(2))
        #expect(state.placedFrame(of: w(1)) == leftHalf)
        #expect(state.placedFrame(of: w(2)) == rightHalf)
    }

    @Test func swapMovesColumnsAndWindowsInsideThem() throws {
        var state = try scrolling(3)
        #expect(state.perform(.swap(.left), now: Fixtures.t0).layoutChanged)
        #expect(columns(state) == [[w(1)], [w(3)], [w(2)]])
        #expect(state.placedFrame(of: w(3)) == leftHalf)

        _ = state.perform(.consumeOrExpel(.right), now: Fixtures.t0)
        #expect(columns(state) == [[w(1)], [w(2), w(3)]])
        #expect(state.perform(.swap(.up), now: Fixtures.t0).layoutChanged)
        #expect(columns(state) == [[w(1)], [w(3), w(2)]])
        #expect(state.perform(.focus(.down), now: Fixtures.t0).focusWindow == w(2))
        _ = state.perform(.consumeOrExpel(.left), now: Fixtures.t0)
        #expect(columns(state) == [[w(1)], [w(2)], [w(3)]])
    }

    @Test func columnWidthsChangeAndKeepTheFocusedColumnInView() throws {
        var state = try scrolling(3)
        _ = state.perform(.resize(.grow), now: Fixtures.t0)
        let grown = try #require(state.placedFrame(of: w(3)))
        #expect(abs(grown.width - (0.6 * 1360 - 8)) < 0.001)
        #expect(abs(grown.maxX - area.maxX) < 0.001)

        _ = state.perform(.cycleColumnWidth, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.columns.columns[2].width == 2.0 / 3)
        _ = state.perform(.balance, now: Fixtures.t0)
        #expect(state.placedFrame(of: w(3)) == rightHalf)
        // BSP-only commands do nothing here.
        #expect(state.perform(.rotate, now: Fixtures.t0) == .none)
    }

    @Test func aColumnReachingOntoAnotherDisplayIsParked() throws {
        var state = try scrolling(2)
        _ = state.perform(.focus(.left), now: Fixtures.t0)
        _ = state.perform(.cycleColumnWidth, now: Fixtures.t0)
        // Column 1 is ⅔ wide, so column 2 sticks out of the laptop onto the external display.
        #expect(state.placedFrame(of: w(2))!.maxX > Fixtures.laptop.frame.maxX)
        #expect(!state.isVisible(w(2)))

        // Partly in view with nothing beside the screen: shown, cut off by the screen edge.
        var single = try scrolling(2, displays: [Fixtures.laptop])
        _ = single.perform(.focus(.left), now: Fixtures.t0)
        _ = single.perform(.cycleColumnWidth, now: Fixtures.t0)
        #expect(single.isVisible(w(2)))
    }

    @Test func scrolledOutWindowsAreNotDimmed() throws {
        var state = try scrolling(3)
        _ = state.assignNewWindow(window(4, pid: 200), now: Fixtures.t0)
        _ = state.noteFocus(w(4), now: Fixtures.t0)
        // In view: 3 (pid 100) and 4 (pid 200, focused); 1 and 2 are parked.
        #expect(state.windowsToDim() == [w(3)])
    }

    @Test func toggleLayoutReturnsToScroll() throws {
        var state = try scrolling(3)
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .float)
        // Windows scrolled out come back inside the window area.
        #expect(area.contains(try #require(state.placedFrame(of: w(1)))))
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .scroll)
        #expect(columns(state) == [[w(1)], [w(2)], [w(3)]])
        #expect(state.placedFrame(of: w(3)) == rightHalf)
    }

    @Test func switchingBetweenBSPAndScrollKeepsTheOnScreenOrder() throws {
        var state = try Fixtures.threeWorkspaces()
        _ = state.noteFocusedDisplay(1)
        _ = state.assignNewWindow(window(1), now: Fixtures.t0)
        _ = state.noteFocus(w(1), now: Fixtures.t0)
        _ = state.assignNewWindow(window(2), now: Fixtures.t0)
        _ = state.noteFocus(w(2), now: Fixtures.t0)
        _ = state.perform(.swap(.left), now: Fixtures.t0)
        // BSP: 2 left, 1 right.
        _ = state.perform(.setLayout(.scroll), now: Fixtures.t0)
        #expect(columns(state) == [[w(2)], [w(1)]])
        #expect(state.placedFrame(of: w(2)) == leftHalf)

        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .scroll)
        _ = state.perform(.setLayout(.bsp), now: Fixtures.t0)
        #expect(state.placedFrame(of: w(2)) == leftHalf)
        #expect(state.perform(.setLayout(.bsp), now: Fixtures.t0) == .none)
    }

    @Test func floatingWindowsStayOutOfTheColumns() throws {
        var state = try scrolling(2)
        _ = state.perform(.toggleFloat, now: Fixtures.t0)
        #expect(columns(state) == [[w(1)]])
        #expect(state.placedFrame(of: w(1)) == leftHalf)
        _ = state.perform(.toggleFloat, now: Fixtures.t0)
        #expect(columns(state) == [[w(1)], [w(2)]])
        _ = state.assignNewWindow(window(3, resizable: false), now: Fixtures.t0)
        #expect(columns(state) == [[w(1)], [w(2)]])
    }

    @Test func aWindowTooWideForItsColumnWidensIt() throws {
        var state = try scrolling(2)
        #expect(state.widenColumnRefusingCell(w(2), actualSize: CGSize(width: 900, height: 946)) == true)
        #expect(abs(state.placedFrame(of: w(2))!.width - 900) < 0.001)
        #expect(state.isVisible(w(2)))
        // Too tall, or wider than the window area: it has to float instead.
        #expect(state.widenColumnRefusingCell(w(2), actualSize: CGSize(width: 900, height: 1200)) == false)
        #expect(state.widenColumnRefusingCell(w(2), actualSize: CGSize(width: 1500, height: 900)) == false)
    }

    @Test func draggingAColumnEdgeSetsItsWidth() throws {
        var state = try scrolling(2)
        #expect(state.resizeTiledWindow(w(1), to: CGRect(x: 236, y: 42, width: 812, height: 946)) == true)
        #expect(abs(state.placedFrame(of: w(1))!.width - 812) < 0.001)
        // Moving the left edge keeps the right one in place.
        _ = state.noteFocus(w(2), now: Fixtures.t0)
        let before = try #require(state.placedFrame(of: w(2)))
        #expect(state.resizeTiledWindow(w(2), to: CGRect(x: before.minX - 100, y: 42, width: before.width + 100, height: 946)) == true)
        #expect(abs(state.placedFrame(of: w(2))!.maxX - before.maxX) < 0.001)
    }

    @Test func droppingOnAWindowInViewSwapsWithIt() throws {
        var state = try scrolling(3)
        let drop = state.dropTiledWindow(w(3), at: CGPoint(x: leftHalf.midX, y: leftHalf.midY))
        #expect(drop == .swapped(with: w(2)))
        #expect(columns(state) == [[w(1)], [w(3)], [w(2)]])
    }

    @Test func savedColumnsAreRestored() throws {
        var state = try scrolling(3)
        let saved = try #require(state.workspace(state.id("代码"))?.columns)
        _ = state.perform(.setLayout(.bsp), now: Fixtures.t0)
        state.restoreLayout(of: state.id("代码"), mode: .float, tree: BSPTree(), columns: saved, tilingLayout: .scroll)
        #expect(state.workspace(state.id("代码"))?.layout == .float)
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.columns == saved)
    }

    @Test func movingAWindowAwayScrollsToTheNextOne() throws {
        var state = try scrolling(3)
        _ = state.noteFocus(w(1), now: Fixtures.t0)
        _ = state.perform(.moveWindow(state.workspaces[1].id), now: Fixtures.t0)
        #expect(state.focusedWindow == w(3))
        #expect(state.isVisible(w(3)))
    }
}
