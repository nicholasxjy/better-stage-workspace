import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import BetterStage
import WorkspaceCore

/// End-to-end scroll layout: a workspace in scroll layout on the main display lays out real
/// windows of the helper app, and they are shown or parked the way the coordinator does it.
/// Every window has to end up where the model says: in its cell when visible, parked otherwise.
@MainActor
@Suite("End to end: scroll layout", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["BETTERSTAGE_E2E"] == "1", "set BETTERSTAGE_E2E=1 to run"))
final class ScrollE2ETests {
    let host: WindowHost
    let supervisor = PlacementSupervisor(placer: WindowPlacer())
    let events = SupervisorEvents()
    var state: WorkspaceState
    let main: DisplayInfo
    var windows: [HostedWindow] = []

    init() throws {
        try #require(AXIsProcessTrusted(), "the process running the tests needs Accessibility permission")
        host = try WindowHost()
        let config = try ConfigLoader.resolve(data: Data(#"{ "layout": { "default": "scroll" }, "workspaces": [ {} ] }"#.utf8)).config
        let displays = Displays.current()
        guard let main = displays.first(where: { $0.isMain }) else { throw E2EFailure(description: "no main display") }
        self.main = main
        state = WorkspaceState(config: config, displays: displays)
        _ = state.noteFocusedDisplay(main.id)
        supervisor.displays = { NSScreen.screens.map { ScreenSpace.toAX($0.frame) } }
        supervisor.onRefusal = { [events] id, size in events.refusals.append((id, size, Date())) }
        supervisor.onSettled = { [events] in events.settled += 1 }
    }

    /// Opens windows one after another, each focused, as the user would.
    private func open(_ count: Int) async throws {
        let area = try #require(state.availableFrame(for: main.id))
        for n in 1...count {
            let frame = CGRect(x: area.minX + CGFloat(n) * 40, y: area.minY + 40, width: 500, height: 300)
            let window = try await host.open("col\(n)", frame)
            windows.append(window)
            _ = state.assignNewWindow(WindowDescriptor(id: window.id, pid: host.pid, bundleID: nil, frame: frame), now: Date())
            _ = state.noteFocus(window.id, now: Date())
        }
    }

    /// What `Coordinator.reconcileWindows` asks for: shown at the placed frame, or parked.
    private func target(of id: WindowID) -> PlacementSupervisor.Target {
        let frame = state.placedFrame(of: id)!
        if state.isVisible(id) { return .shown(frame) }
        let displays = state.displays.map(\.frame)
        return .parked(ParkingGeometry.parkedOrigin(windowSize: frame.size, display: main.frame, allDisplays: displays))
    }

    private func reconcile() {
        supervisor.apply(windows.map {
            .init(id: $0.id, pid: host.pid, element: $0.element, target: target(of: $0.id), followup: .check)
        }, focus: nil)
    }

    private func inPlace(_ window: HostedWindow) -> Bool {
        guard let frame = window.frame else { return false }
        switch target(of: window.id) {
        case .shown(let cell): return PlacementCheck.matches(frame, cell)
        case .parked: return ParkingGeometry.looksParked(frame, displays: supervisor.displays())
        }
    }

    /// Places everything, waits until every window is where the model says, and checks it stays there.
    private func reconcileAndSettle() async throws {
        reconcile()
        try await until(8) { windows.allSatisfy(inPlace) && windows.allSatisfy { !supervisor.isPlacing($0.id) } }
        try await Task.sleep(for: .milliseconds(600))
        for window in windows {
            #expect(inPlace(window), "\(window.id) at \(String(describing: window.frame)), wanted \(target(of: window.id))")
        }
        #expect(events.refusals.isEmpty)
    }

    @Test func columnsOutOfViewAreParkedAndComeBackWhenFocused() async throws {
        try await open(3)
        try await reconcileAndSettle()
        #expect(!state.isVisible(windows[0].id))
        #expect(state.isVisible(windows[1].id) && state.isVisible(windows[2].id))

        // Focus left twice: the first column scrolls in, the last one out.
        _ = state.perform(.focus(.left), now: Date())
        let scrolled = state.perform(.focus(.left), now: Date())
        #expect(scrolled.layoutChanged)
        try await reconcileAndSettle()
        #expect(state.isVisible(windows[0].id))
        #expect(!state.isVisible(windows[2].id))
    }

    @Test func aColumnPartlyInViewIsCutOffOrParked() async throws {
        try await open(2)
        // The first column ⅔ wide: the second one reaches past the right edge of the window area.
        _ = state.perform(.focus(.left), now: Date())
        _ = state.perform(.cycleColumnWidth, now: Date())
        let second = try #require(state.placedFrame(of: windows[1].id))
        #expect(second.maxX > main.frame.maxX)
        try await reconcileAndSettle()
        let displayToTheRight = state.displays.contains { $0.id != main.id && $0.frame.intersects(second) }
        // With no display beside the screen, macOS keeps the window there, cut off by the edge.
        #expect(state.isVisible(windows[1].id) == !displayToTheRight)

        // Focus the second column: now the first one reaches out past the left edge, onto a
        // display on the left if there is one.
        _ = state.perform(.focus(.right), now: Date())
        let first = try #require(state.placedFrame(of: windows[0].id))
        #expect(first.minX < main.frame.minX)
        try await reconcileAndSettle()
    }

    @Test func consumingAndResizingColumnsPlacesTheirWindows() async throws {
        try await open(3)
        _ = state.perform(.consumeOrExpel(.left), now: Date())
        _ = state.perform(.resize(.grow), now: Date())
        try await reconcileAndSettle()
        let stacked = windows[1...2].map { state.placedFrame(of: $0.id)! }
        #expect(stacked[0].minX == stacked[1].minX && stacked[0].maxY < stacked[1].minY)
    }
}
