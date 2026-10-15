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

/// The front card's frame below a band of `peeking` card edges and the 8 pt inner gap.
private func front(peeking: Int) -> CGRect {
    guard peeking > 0 else { return area }
    let top = area.minY + CGFloat(peeking) * WindowStack.peekHeight + 8
    return CGRect(x: area.minX, y: top, width: area.width, height: area.maxY - top)
}

/// "代码" in stack layout, active on the laptop, with windows opened and focused in order.
private func stacked(_ count: UInt32) throws -> WorkspaceState {
    var state = try Fixtures.threeWorkspaces(layout: "stack")
    _ = state.noteFocusedDisplay(1)
    for id in 1...count {
        _ = state.assignNewWindow(window(id, pid: Int32(100 + id)), now: Fixtures.t0)
        _ = state.noteFocus(w(id), now: Fixtures.t0)
    }
    return state
}

private func deck(_ state: WorkspaceState) -> [WindowID] {
    state.workspace(state.id("代码"))?.stack.windows ?? []
}

@Suite("Stack layout")
struct StackLayoutTests {
    @Test func aSingleWindowFillsTheArea() throws {
        let state = try stacked(1)
        #expect(state.placedFrame(of: w(1)) == area)
        #expect(state.stackBand(of: state.id("代码")) == nil)
    }

    @Test func newWindowsGoOnTopAndTheOthersWaitBehind() throws {
        let state = try stacked(3)
        #expect(deck(state) == [w(3), w(2), w(1)])
        #expect(state.placedFrame(of: w(3)) == front(peeking: 2))
        #expect(state.isVisible(w(3)))
        #expect(!state.isVisible(w(2)) && !state.isVisible(w(1)))
        #expect(state.isTiled(w(1)))
        let band = try #require(state.stackBand(of: state.id("代码")))
        #expect(band.frame == CGRect(x: area.minX, y: area.minY, width: area.width, height: 2 * WindowStack.peekHeight))
        #expect(band.peeking == [w(2), w(1)])
        #expect(band.hidden == 0)
    }

    @Test func upAndDownFlipTheDeck() throws {
        var state = try stacked(3)
        let up = state.perform(.focus(.up), now: Fixtures.t0)
        #expect(up.focusWindow == w(2))
        #expect(up.layoutChanged)
        #expect(deck(state) == [w(2), w(1), w(3)])
        #expect(state.isVisible(w(2)) && !state.isVisible(w(3)))

        #expect(state.perform(.focus(.down), now: Fixtures.t0).focusWindow == w(3))
        #expect(deck(state) == [w(3), w(2), w(1)])
        #expect(state.perform(.focus(.left), now: Fixtures.t0) == .none)
        // Flipping on goes round the whole deck.
        for expected in [w(2), w(1), w(3)] {
            #expect(state.perform(.focus(.up), now: Fixtures.t0).focusWindow == expected)
        }
    }

    @Test func aSingleCardDoesNotFlip() throws {
        var state = try stacked(1)
        #expect(state.perform(.focus(.up), now: Fixtures.t0) == .none)
    }

    @Test func focusFromTheSystemBringsTheCardToTheFront() throws {
        var state = try stacked(4)
        let transition = state.noteFocus(w(2), now: Fixtures.t0)
        #expect(transition.layoutChanged)
        #expect(deck(state) == [w(2), w(1), w(4), w(3)])
        #expect(state.isVisible(w(2)) && !state.isVisible(w(4)))
    }

    @Test func clickingAPeekingCardBringsItToTheFront() throws {
        var state = try stacked(3)
        let transition = state.bringToFront(w(1))
        #expect(transition.focusWindow == w(1))
        #expect(state.focusedWindow == w(1))
        #expect(deck(state) == [w(1), w(3), w(2)])
        // Not a stack card: nothing happens.
        _ = state.assignNewWindow(window(9, resizable: false), now: Fixtures.t0)
        #expect(state.bringToFront(w(9)) == .none)
    }

    @Test func closingTheFrontCardShowsTheNextOne() throws {
        var state = try stacked(3)
        _ = state.perform(.focus(.up), now: Fixtures.t0)
        _ = state.removeWindow(w(2), now: Fixtures.t0)
        #expect(state.focusedWindow == w(1))
        #expect(state.isVisible(w(1)))
        #expect(state.placedFrame(of: w(1)) == front(peeking: 1))
    }

    @Test func movingTheFrontCardAwayShowsTheNextOne() throws {
        var state = try stacked(3)
        _ = state.perform(.moveWindow(state.workspaces[1].id), now: Fixtures.t0)
        #expect(state.focusedWindow == w(2))
        #expect(state.isVisible(w(2)))
    }

    @Test func manyCardsPeekThreeAndCountTheRest() throws {
        let state = try stacked(6)
        let band = try #require(state.stackBand(of: state.id("代码")))
        #expect(band.peeking == [w(5), w(4), w(3)])
        #expect(band.hidden == 2)
        #expect(state.placedFrame(of: w(6)) == front(peeking: 3))
    }

    @Test func onlyTheFrontCardIsDimmed() throws {
        var state = try stacked(3)
        _ = state.assignNewWindow(window(4, pid: 103, resizable: false), now: Fixtures.t0)
        _ = state.noteFocus(w(4), now: Fixtures.t0)
        // In view: the front card 3 and floating window 4 of the same app; nothing to dim.
        #expect(state.windowsToDim().isEmpty)
        _ = state.noteFocus(w(3), now: Fixtures.t0)
        _ = state.perform(.focus(.up), now: Fixtures.t0)
        // Front card 2 is focused: 4 (pid 103) is dimmed, the cards behind are parked.
        #expect(state.windowsToDim() == [w(4)])
    }

    @Test func treeCommandsDoNothing() throws {
        var state = try stacked(2)
        #expect(state.perform(.swap(.up), now: Fixtures.t0) == .none)
        #expect(state.perform(.resize(.grow), now: Fixtures.t0) == .none)
        #expect(state.perform(.balance, now: Fixtures.t0) == .none)
        #expect(state.perform(.rotate, now: Fixtures.t0) == .none)
        #expect(state.resizeTiledWindow(w(2), to: CGRect(x: 300, y: 100, width: 800, height: 600)) == false)
    }

    @Test func floatingWindowsStayOutOfTheDeck() throws {
        var state = try stacked(2)
        _ = state.perform(.toggleFloat, now: Fixtures.t0)
        #expect(deck(state) == [w(1)])
        #expect(state.isVisible(w(1)) && state.isVisible(w(2)))
        _ = state.perform(.toggleFloat, now: Fixtures.t0)
        #expect(deck(state) == [w(2), w(1)])
    }

    @Test func switchingLayoutsKeepsTheFocusedWindowInFront() throws {
        var state = try Fixtures.threeWorkspaces()
        _ = state.noteFocusedDisplay(1)
        for id in [UInt32(1), 2, 3] {
            _ = state.assignNewWindow(window(id), now: Fixtures.t0)
            _ = state.noteFocus(w(id), now: Fixtures.t0)
        }
        _ = state.noteFocus(w(2), now: Fixtures.t0)
        _ = state.perform(.setLayout(.stack), now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .stack)
        #expect(deck(state).first == w(2))
        #expect(Set(deck(state)) == [w(1), w(2), w(3)])

        // toggle-layout goes to free layout and back to stack.
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .float)
        _ = state.perform(.toggleLayout, now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.layout == .stack)
        _ = state.perform(.setLayout(.bsp), now: Fixtures.t0)
        #expect(state.workspace(state.id("代码"))?.tree.windows.count == 3)
    }

    @Test func aSavedDeckIsRestored() throws {
        var state = try stacked(3)
        _ = state.perform(.focus(.up), now: Fixtures.t0)
        let saved = try #require(state.workspace(state.id("代码"))?.stack)
        _ = state.perform(.setLayout(.bsp), now: Fixtures.t0)
        state.restoreLayout(of: state.id("代码"), mode: .stack, tree: BSPTree(), stack: saved)
        #expect(state.workspace(state.id("代码"))?.stack == saved)
        #expect(state.workspace(state.id("代码"))?.tilingLayout == .stack)
    }
}
