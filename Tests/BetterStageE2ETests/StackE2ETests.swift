import AppKit
import ApplicationServices
import Foundation
import Testing
@testable import BetterStage
import WorkspaceCore

/// End-to-end stack layout: a workspace in stack layout on the main display lays out real windows
/// of the helper app, shown or parked the way the coordinator does it. Every window has to end up
/// where the model says: the front card below the band, the cards behind it parked.
@MainActor
@Suite("End to end: stack layout", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["BETTERSTAGE_E2E"] == "1", "set BETTERSTAGE_E2E=1 to run"))
final class StackE2ETests {
    let host: WindowHost
    let supervisor = PlacementSupervisor(placer: WindowPlacer())
    let events = SupervisorEvents()
    var state: WorkspaceState
    let main: DisplayInfo
    var windows: [HostedWindow] = []

    init() throws {
        try #require(AXIsProcessTrusted(), "the process running the tests needs Accessibility permission")
        host = try WindowHost()
        let config = try ConfigLoader.resolve(data: Data(#"{ "layout": { "default": "stack" }, "workspaces": [ {} ] }"#.utf8)).config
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
            let window = try await host.open("card\(n)", frame)
            windows.append(window)
            _ = state.assignNewWindow(WindowDescriptor(id: window.id, pid: host.pid, bundleID: nil, frame: frame), now: Date())
            _ = state.noteFocus(window.id, now: Date())
        }
    }

    /// What `Coordinator.reconcileWindows` asks for: shown at the placed frame, or parked.
    private func target(of id: WindowID) -> PlacementSupervisor.Target {
        let frame = state.placedFrame(of: id)!
        if state.isVisible(id) { return .shown(frame) }
        return .parked(ParkingGeometry.parkedOrigin(windowSize: frame.size, display: main.frame,
                                                    allDisplays: state.displays.map(\.frame)))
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
        supervisor.apply(windows.map {
            .init(id: $0.id, pid: host.pid, element: $0.element, target: target(of: $0.id), followup: .check)
        }, focus: nil)
        try await until(8) { windows.allSatisfy(inPlace) && windows.allSatisfy { !supervisor.isPlacing($0.id) } }
        try await Task.sleep(for: .milliseconds(600))
        for window in windows {
            #expect(inPlace(window), "\(window.id) at \(String(describing: window.frame)), wanted \(target(of: window.id))")
        }
        #expect(events.refusals.isEmpty)
    }

    @Test func onlyTheFrontCardIsShownAndFlippingSwapsItWithTheNext() async throws {
        try await open(3)
        try await reconcileAndSettle()
        #expect(windows.map { state.isVisible($0.id) } == [false, false, true])
        // Below the band where the two cards behind peek out.
        let band = try #require(state.stackBand(of: state.activeWorkspace[main.id]!))
        #expect(windows[2].frame.map { $0.minY > band.frame.maxY } == true)

        _ = state.perform(.focus(.up), now: Date())
        try await reconcileAndSettle()
        #expect(windows.map { state.isVisible($0.id) } == [false, true, false])

        _ = state.perform(.focus(.down), now: Date())
        try await reconcileAndSettle()
        #expect(windows.map { state.isVisible($0.id) } == [false, false, true])
    }

    @Test func closingTheFrontCardShowsTheNextOneFullSize() async throws {
        try await open(2)
        try await reconcileAndSettle()
        _ = state.removeWindow(windows[1].id, now: Date())
        try await host.send("close card2", reply: "closed card2")
        windows.removeLast()
        try await reconcileAndSettle()
        #expect(windows[0].frame.map { PlacementCheck.matches($0, state.availableFrame(for: main.id)!) } == true)
    }
}
