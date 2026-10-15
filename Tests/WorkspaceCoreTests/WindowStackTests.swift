import CoreGraphics
import Foundation
import Testing
@testable import WorkspaceCore

private func w(_ n: UInt32) -> WindowID { WindowID(n) }

private let area = CGRect(x: 0, y: 0, width: 1000, height: 600)

/// Opened 1, 2, 3, 4 in turn: each new card goes on top, so 4 is in front.
private func deck(_ count: UInt32 = 4) -> WindowStack {
    var stack = WindowStack()
    for id in 1...count { stack.insert(w(id)) }
    return stack
}

@Suite("Window stack")
struct WindowStackTests {
    @Test func aSingleCardFillsTheArea() {
        let stack = deck(1)
        #expect(stack.band(in: area) == nil)
        #expect(stack.frames(in: area, gap: 8) == [w(1): area])
    }

    @Test func cardsBehindPeekOutAboveTheFrontOne() {
        let stack = deck(3)
        #expect(stack.windows == [w(3), w(2), w(1)])
        #expect(stack.peeking == [w(2), w(1)])
        #expect(stack.band(in: area) == CGRect(x: 0, y: 0, width: 1000, height: 60))
        // Every card has the front frame, below the band and the gap.
        let front = CGRect(x: 0, y: 68, width: 1000, height: 532)
        #expect(stack.frames(in: area, gap: 8) == [w(1): front, w(2): front, w(3): front])
    }

    @Test func atMostThreeCardsPeekAndTheRestAreCounted() {
        let stack = deck(6)
        #expect(stack.peeking == [w(5), w(4), w(3)])
        #expect(stack.hiddenCount == 2)
        #expect(stack.band(in: area)?.height == 3 * WindowStack.peekHeight)
    }

    @Test func flippingTurnsTheDeckRound() {
        var stack = deck()
        #expect(stack.flip(by: 1) == w(3))
        #expect(stack.windows == [w(3), w(2), w(1), w(4)])
        #expect(stack.flip(by: -1) == w(4))
        #expect(stack.windows == [w(4), w(3), w(2), w(1)])
        // Flipping on in one direction visits every card and comes back round.
        var visited: [WindowID] = []
        for _ in 0..<4 { visited.append(stack.flip(by: 1)!) }
        #expect(visited == [w(3), w(2), w(1), w(4)])
        var single = deck(1)
        #expect(single.flip(by: 1) == nil)
    }

    @Test func bringingACardToTheFrontKeepsTheOrderRoundTheDeck() {
        var stack = deck()
        #expect(stack.bringToFront(w(2)) == true)
        #expect(stack.windows == [w(2), w(1), w(4), w(3)])
        #expect(stack.bringToFront(w(2)) == false)
    }

    @Test func removingPruningAndSwapping() {
        var stack = deck()
        stack.remove(w(4))
        #expect(stack.front == w(3))
        stack.swap(w(3), w(1))
        #expect(stack.windows == [w(1), w(2), w(3)])
        stack.prune(keeping: [w(2), w(3)])
        #expect(stack.windows == [w(2), w(3)])
    }

    @Test func roundTripsThroughJSON() throws {
        let stack = deck()
        #expect(try JSONDecoder().decode(WindowStack.self, from: JSONEncoder().encode(stack)) == stack)
    }
}
