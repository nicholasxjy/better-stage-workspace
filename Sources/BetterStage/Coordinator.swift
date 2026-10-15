import AppKit
import WorkspaceCore

@MainActor
protocol FrameSource: AnyObject {
    var framesPerSecond: Double { get set }
    /// Windows to capture continuously, and windows that need one still frame, with pixel sizes.
    func setDesired(live: [WindowID: CGSize], still: [WindowID: CGSize])
    func stopAll()
}

extension WindowCaptureService: FrameSource {}

/// Glue between the pure workspace model and the system: window events in, window placement,
/// focus, previews and strips out. Tiled windows are placed by their workspace's BSP tree or
/// stack and kept there by the placement supervisor; the user's drags and edge resizes on them
/// are translated back into tree operations.
@MainActor
final class Coordinator: WindowTrackerDelegate {
    private(set) var state: WorkspaceState
    private(set) var config: ResolvedConfig
    private(set) var warnings: [String] = []
    let demo: DemoContent?

    let hub = PreviewHub()
    private let frames: FrameSource
    private let tracker = WindowTracker()
    private let supervisor = PlacementSupervisor(placer: WindowPlacer())
    private let hotkeys = HotkeyCenter()
    private let dimmer = Dimmer()
    private let recovery = RecoveryStore.standard
    private var strips: [DisplayID: StripController] = [:]
    /// Per display, the edges of the cards behind the front window of a stack.
    private var bands: [DisplayID: StackBandController] = [:]
    /// Titles of cards behind the front window, read once as they go behind it.
    private var cardTitles: [WindowID: String] = [:]
    private var pendingFrames: [WindowID: DispatchWorkItem] = [:]
    /// Free windows the user moved or resized: their frame changed while the pointer held them.
    private var userTouched: Set<WindowID> = []
    /// Where the left button went down, in AX coordinates, while it is down. A window whose frame
    /// changes meanwhile is the user's to move only if the button went down on it.
    private var mouseDownPoint: CGPoint?
    private var mouseMonitor: Any?
    /// How far outside a window its resize handles reach.
    private static let grabReach: CGFloat = 10
    /// A tiled window the user is dragging, by its title bar or an edge.
    private struct Interaction {
        let window: WindowID
        /// Where it was when the drag began.
        let start: CGRect
        var lastFrame: CGRect
        var resized = false
        /// Edges the pointer moved so far; only their split lines follow.
        var edges: Set<Direction> = []
    }
    private var interaction: Interaction?
    private var interactionTimer: Timer?
    /// Live reflow placements still running; a newer request waits for them instead of piling up.
    private var reflowInFlight = false
    private var reflowPending = false
    private var recoverySnapshot = RecoveryStore.Snapshot()
    /// Windows whose preview predates their last time on screen; they need a new frame.
    private var outdatedPreviews: Set<WindowID> = []
    private var lastActiveWorkspaces: Set<WorkspaceID> = []
    private var configWatcher: ConfigWatcher?
    private var saveScheduled = false
    private var uiRefreshScheduled = false
    private var trackingStarted = false
    private var permissionTimer: Timer?
    /// Small pre-rendered app icons; dropped once an app has no managed windows left.
    private var iconCache: [pid_t: CGImage] = [:]
    /// Last notice and when it was computed; permission and Stage Manager checks are system calls.
    private var noticeCache: (notice: StripNotice?, at: Date)?

    /// Called after every UI refresh, e.g. to update the status item.
    var onChange: (() -> Void)?

    init(demo: Bool) {
        let loaded = demo ? DemoContent.config() : ConfigStore.load()
        config = loaded.config
        warnings = loaded.warnings
        state = WorkspaceState(config: loaded.config, displays: Displays.current())
        if demo {
            let content = DemoContent(hub: hub)
            self.demo = content
            frames = content
            content.populate(&state)
        } else {
            self.demo = nil
            frames = WindowCaptureService(hub: hub)
        }
        frames.framesPerSecond = config.previewFramesPerSecond
    }

    // MARK: Lifecycle

    func start() {
        applyTheme()
        registerHotkeys()
        supervisor.displays = { [weak self] in self?.state.displays.map(\.frame) ?? [] }
        supervisor.onRefusal = { [weak self] id, size in self?.windowRefusedCell(id, size: size) }
        // Free windows: see what the app made of the frame, as after the user moved them.
        supervisor.onPlaced = { [weak self] ids in ids.forEach { self?.scheduleSettle($0, after: 0.12) } }
        supervisor.onSettled = { [weak self] in self?.updateDimming() }
        hub.onStatusChange = { [weak self] _, _ in self?.scheduleUIRefresh() }
        hub.onFrame = { [weak self] id in self?.outdatedPreviews.remove(id) }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysChanged() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.dimmer.invalidate()
                self?.refreshUI(animated: false)
            }
        }

        if demo != nil, CommandLine.arguments.contains("--cycle") {
            // Visual and performance check: keep switching workspaces.
            Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.perform(.switchNext) }
            }
        }
        if demo == nil {
            recoverySnapshot = recovery.load()
            let watcher = ConfigWatcher(url: ConfigStore.url) { [weak self] in self?.reloadConfig() }
            watcher.start()
            configWatcher = watcher
            if Permissions.hasAccessibility {
                startTracking()
            } else {
                Permissions.requestAccessibility()
                permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, Permissions.hasAccessibility else { return }
                        self.permissionTimer?.invalidate()
                        self.startTracking()
                    }
                }
            }
            if !Permissions.hasScreenRecording { Permissions.requestScreenRecording() }
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { [weak self] event in
                let down = event.type == .leftMouseDown
                MainActor.assumeIsolated { self?.mouseButton(down: down) }
            }
        }
        refreshUI(animated: false)
    }

    private func startTracking() {
        guard !trackingStarted else { return }
        trackingStarted = true
        noticeCache = nil
        tracker.delegate = self
        tracker.start()
        refreshUI(animated: false)
    }

    /// Brings every parked window back on screen. Used on quit and from the menu.
    func restoreAllWindows() {
        let displayFrames = state.displays.map(\.frame)
        var requests: [PlacementSupervisor.Request] = []
        for (id, window) in state.windows where !window.isMinimized && !window.isFullscreen {
            guard let element = tracker.element(for: id) else { continue }
            switch supervisor.target(of: id) {
            case .shown: continue
            case .parked: break
            case nil:
                // Not placed since its app was hidden: back only if it was parked before.
                guard let frame = element.frame, ParkingGeometry.looksParked(frame, displays: displayFrames) else { continue }
            }
            let frame = state.placedFrame(of: id) ?? window.frame
            requests.append(.init(id: id, pid: window.pid, element: element, target: .shown(frame), followup: .none))
        }
        supervisor.applyNow(requests)
        // Kept so the next launch restores membership and BSP layouts of windows that stay open.
        if demo == nil { recovery.save(state) }
    }

    func shutdown() {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        mouseMonitor = nil
        configWatcher?.stop()
        dimmer.removeAll()
        bands.values.forEach { $0.hide() }
        restoreAllWindows()
        frames.stopAll()
        tracker.stop()
        hotkeys.unregisterAll()
    }

    func reloadConfig() {
        let loaded = ConfigStore.load()
        warnings = loaded.warnings
        config = loaded.config
        // Rebuild membership by workspace index so windows stay where they are; existing layouts,
        // trees and stacks are kept, new gaps and defaults apply to them from now on.
        let old = state
        var fresh = WorkspaceState(config: loaded.config, displays: Displays.current())
        for ws in old.workspaces {
            let hint = fresh.workspaces.first { $0.index == ws.index }?.id
            for id in ws.windowOrder {
                guard let window = old.windows[id] else { continue }
                fresh.adoptExistingWindow(
                    WindowDescriptor(id: id, pid: window.pid, bundleID: window.bundleID, frame: window.frame),
                    workspaceHint: hint, floating: window.isFloating, hasFloatFrame: window.hasFloatFrame)
                fresh.setMinimized(id, window.isMinimized)
                fresh.setFullscreen(id, window.isFullscreen)
                if window.isAppHidden { fresh.setAppHidden(pid: window.pid, true) }
            }
            if let hint {
                fresh.restoreLayout(of: hint, mode: ws.layout, tree: ws.tree, stack: ws.stack, tilingLayout: ws.tilingLayout)
            }
        }
        for (display, active) in old.activeWorkspace {
            guard let index = old.workspace(active)?.index,
                  let id = fresh.workspaces.first(where: { $0.index == index && $0.display == display })?.id else { continue }
            _ = fresh.switchTo(id, now: .distantPast)
        }
        state = fresh
        applyTheme()
        frames.framesPerSecond = config.previewFramesPerSecond
        registerHotkeys()
        strips.values.forEach { $0.close() }
        strips.removeAll()
        commit(.init(layoutChanged: true))
    }

    /// Applies at once and is saved to the config file (the demo keeps it in memory only).
    func setTheme(_ theme: Theme) {
        config.theme = theme
        applyTheme()
        if demo == nil, !ConfigStore.setTheme(theme) {
            warnings.append("无法写入配置文件，主题设置未保存")
        }
        onChange?()
    }

    /// The sidebar, its glass and the menus all follow the app appearance.
    private func applyTheme() {
        switch config.theme {
        case .system: NSApp.appearance = nil
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        }
    }

    func setDimInactiveWindows(_ enabled: Bool) {
        guard demo == nil else { return }
        if !ConfigStore.setDimInactiveWindows(enabled) {
            warnings.append("无法写入配置文件，淡化设置未保存")
            onChange?()
        }
    }

    func toggleLaunchAtLogin() {
        guard LoginItem.isAvailable else { return }
        do {
            if LoginItem.isEnabled || LoginItem.needsApproval {
                try LoginItem.disable()
            } else {
                try LoginItem.enable()
                if LoginItem.needsApproval { LoginItem.openSettings() }
            }
        } catch {
            warnings.append("开机启动设置失败：\(error.localizedDescription)")
        }
        onChange?()
    }

    /// Saved to the config file, so the choice survives restarts; the file watcher reloads it.
    func setLivePreview(_ enabled: Bool) {
        guard demo == nil else { return }
        if !ConfigStore.setLivePreview(enabled) {
            warnings.append("无法写入配置文件，实时预览设置未保存")
            onChange?()
        }
    }

    private func registerHotkeys() {
        let failures = hotkeys.register(config.hotkeys) { [weak self] command in self?.perform(command) }
        warnings += failures
    }

    // MARK: Commands

    func perform(_ command: Command) {
        commit(state.perform(command, now: Date()))
    }

    func select(_ workspace: WorkspaceID) {
        commit(state.switchTo(workspace, now: Date()))
    }

    private func commit(_ transition: Transition) {
        reconcileWindows(focus: transition.focusWindow)
        refreshUI(animated: true)
        scheduleRecoverySave()
    }

    // MARK: Window placement

    /// Asks the supervisor for every window's place: its cell or free frame when its workspace is
    /// on screen, a parking spot otherwise. Windows already there are left alone.
    private func reconcileWindows(focus: WindowID?) {
        let displayFrames = state.displays.map(\.frame)
        var requests: [PlacementSupervisor.Request] = []
        var framesByWorkspace: [WorkspaceID: [WindowID: CGRect]] = [:]
        // Suspended windows are placed again once they return; the pointer owns a dragged window.
        for (id, window) in state.windows where !window.isSuspended && id != interaction?.window {
            guard let element = tracker.element(for: id) else { continue }
            let frames = framesByWorkspace[window.workspace] ?? state.placedFrames(in: window.workspace)
            framesByWorkspace[window.workspace] = frames
            let frame = frames[id] ?? window.frame
            if state.isVisible(id) {
                requests.append(.init(id: id, pid: window.pid, element: element, target: .shown(frame),
                                      followup: state.isTiled(id) ? .check : .report))
            } else {
                let display = state.displayOf(workspace: window.workspace)?.frame ?? displayFrames.first ?? .zero
                let origin = ParkingGeometry.parkedOrigin(windowSize: frame.size, display: display, allDisplays: displayFrames)
                requests.append(.init(id: id, pid: window.pid, element: element, target: .parked(origin), followup: .check))
            }
        }
        var focusTarget: WindowPlacer.Focus?
        if let focus, let window = state.windows[focus], let element = tracker.element(for: focus),
           let app = tracker.appElement(for: window.pid) {
            focusTarget = .init(app: app, window: element)
        }
        supervisor.apply(requests, focus: focusTarget)
    }

    /// The window's current target as a request, for putting it back.
    private func placementRequest(for id: WindowID) -> PlacementSupervisor.Request? {
        guard let window = state.windows[id], let element = tracker.element(for: id),
              let target = supervisor.target(of: id) else { return nil }
        let followup: PlacementSupervisor.Followup = state.isTiled(id) || !state.isVisible(id) ? .check : .report
        return .init(id: id, pid: window.pid, element: element, target: target, followup: followup)
    }

    /// The app keeps the window larger than its cell: it floats at that size over the cell. A
    /// window that went to native full screen meanwhile only gives its cell back.
    private func windowRefusedCell(_ id: WindowID, size: CGSize) {
        guard let window = state.windows[id], state.isTiled(id) else { return }
        if tracker.element(for: id)?.isFullScreen == true {
            state.setFullscreen(id, true)
        } else {
            guard state.floatWindowRefusingCell(id, actualSize: size) else { return }
            let app = tracker.application(for: window.pid)?.localizedName ?? "窗口"
            warnings.append("「\(app)」的最小尺寸放不进平铺格子，已改为浮动")
        }
        supervisor.invalidate(id)
        commit(.init(layoutChanged: true))
    }

    // MARK: WindowTrackerDelegate

    func trackerDidDiscover(_ windows: [TrackedWindow], atLaunch: Bool) {
        guard atLaunch else {
            windows.forEach(trackerWindowCreated)
            return
        }
        let displayFrames = state.displays.map(\.frame)
        for window in windows {
            let saved = recoverySnapshot.entry(for: window.id).flatMap { $0.pid == window.pid ? $0 : nil }
            let parked = ParkingGeometry.looksParked(window.frame, displays: displayFrames)
            var logical = saved?.frame ?? window.frame
            if saved == nil, parked, let main = state.mainDisplay, let area = state.availableFrame(for: main) {
                // Parked by a previous run we know nothing about: bring it to the middle of the main display.
                logical = CGRect(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2,
                                 width: window.frame.width, height: window.frame.height)
            }
            let hint = saved.flatMap { entry in state.workspaces.first { $0.index == entry.workspaceIndex }?.id }
            var descriptor = window.descriptor
            descriptor.frame = logical
            state.adoptExistingWindow(descriptor, workspaceHint: hint, floating: saved?.floating)
            state.setMinimized(window.id, window.isMinimized)
            if window.isAppHidden { state.setAppHidden(pid: window.pid, true) }
            if window.isMinimized { hub.setStatus(.minimized, for: window.id) }
        }
        for saved in recoverySnapshot.layouts {
            guard let ws = state.workspaces.first(where: { $0.index == saved.workspaceIndex }) else { continue }
            state.restoreLayout(of: ws.id, mode: saved.layout, tree: saved.tree, stack: saved.stack ?? WindowStack(),
                                tilingLayout: saved.tilingLayout)
        }
        recoverySnapshot = RecoveryStore.Snapshot()
        commit(.none)
    }

    func trackerWindowCreated(_ window: TrackedWindow) {
        guard state.windows[window.id] == nil else { return }
        let transition = state.assignNewWindow(window.descriptor, now: Date())
        if window.isAppHidden { state.setAppHidden(pid: window.pid, true) }
        commit(transition)
    }

    func trackerWindowDestroyed(_ id: WindowID) {
        supervisor.forget(id)
        userTouched.remove(id)
        if interaction?.window == id {
            interactionTimer?.invalidate()
            interactionTimer = nil
            interaction = nil
        }
        pendingFrames.removeValue(forKey: id)?.cancel()
        hub.forget(id)
        cardTitles[id] = nil
        outdatedPreviews.remove(id)
        let pid = state.windows[id]?.pid
        commit(state.removeWindow(id, now: Date()))
        if let pid, !state.windows.values.contains(where: { $0.pid == pid }) { iconCache[pid] = nil }
    }

    func trackerWindowFocused(_ id: WindowID) {
        let transition = state.noteFocus(id, now: Date())
        if transition.layoutChanged {
            commit(transition)
        } else {
            // Focus order is the preview stacking order.
            scheduleUIRefresh()
        }
    }

    func trackerFocusLeftManagedWindows() {}

    func trackerWindowFrameChanged(_ id: WindowID) {
        // Our own placements echo back while they run.
        guard !supervisor.isPlacing(id) else { return }
        if isGrabbed(id) {
            if state.isTiled(id), state.isVisible(id) {
                beginInteraction(with: id)
                return
            }
            userTouched.insert(id)
        }
        if interaction?.window == id { return }
        scheduleSettle(id, after: 0.06)
    }

    func trackerApplication(_ pid: pid_t, hidden: Bool) {
        for (id, window) in state.windows where window.pid == pid { supervisor.invalidate(id) }
        state.setAppHidden(pid: pid, hidden)
        commit(.init(layoutChanged: true))
    }

    // MARK: Pointer

    private func mouseButton(down: Bool) {
        guard !down else {
            mouseDownPoint = ScreenSpace.toAX(NSEvent.mouseLocation)
            return
        }
        mouseDownPoint = nil
        if interaction != nil { finishInteraction() }
        // Closing a window in the background does not always report it gone.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated { self?.tracker.collectClosedWindows() }
        }
    }

    /// Whether the user rather than the app is moving or resizing the window: the left button is
    /// down and went down on the window or within reach of its edges. Without a recorded press
    /// (it went down on our own sidebar, say) the pointer has to be there now.
    private func isGrabbed(_ id: WindowID) -> Bool {
        guard NSEvent.pressedMouseButtons & 1 != 0, state.isVisible(id),
              let frame = supervisor.frame(of: id) ?? state.placedFrame(of: id) else { return false }
        let point = mouseDownPoint ?? ScreenSpace.toAX(NSEvent.mouseLocation)
        return frame.insetBy(dx: -Self.grabReach, dy: -Self.grabReach).contains(point)
    }

    // MARK: Dragging tiled windows

    /// Follows a tiled window while the mouse button is down. AX notifications alone arrive too
    /// irregularly for a live reflow, so the frame is polled until the button is released.
    private func beginInteraction(with id: WindowID) {
        if interaction?.window == id {
            trackInteraction()
            return
        }
        if interaction != nil { finishInteraction() }
        guard let start = supervisor.frame(of: id) else { return }
        pendingFrames.removeValue(forKey: id)?.cancel()
        // The pointer owns the window now; nothing places or checks it until the release.
        supervisor.record(id, at: start)
        interaction = Interaction(window: id, start: start, lastFrame: start)
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.trackInteraction() }
        }
        RunLoop.main.add(timer, forMode: .common)
        interactionTimer = timer
        trackInteraction()
    }

    /// While an edge is dragged the split lines follow it and the neighbours resize live. A drag by
    /// the title bar only moves the window; what happens is decided on release.
    private func trackInteraction() {
        guard let current = interaction else { return }
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            finishInteraction()
            return
        }
        guard let frame = tracker.element(for: current.window)?.frame, !frame.isAlmostEqual(to: current.lastFrame) else { return }
        interaction?.lastFrame = frame
        supervisor.record(current.window, at: frame)
        let resized = abs(frame.width - current.start.width) > 1 || abs(frame.height - current.start.height) > 1
        guard resized else { return }
        // An edge follows the pointer from its first move on, also back to where it started.
        let edges = current.edges.union(FrameMath.movedEdges(from: current.start, to: frame))
        interaction?.resized = true
        interaction?.edges = edges
        if state.resizeTiledWindow(current.window, to: frame, edges: edges) { reflowLive(around: current.window) }
    }

    /// Places the other windows of the dragged window's workspace, leaving the dragged one alone.
    private func reflowLive(around dragged: WindowID) {
        guard !reflowInFlight else {
            reflowPending = true
            return
        }
        guard let ws = state.windows[dragged]?.workspace, let order = state.workspace(ws)?.windowOrder else { return }
        var requests: [PlacementSupervisor.Request] = []
        for id in order where id != dragged {
            guard let window = state.windows[id], !window.isSuspended, state.isVisible(id),
                  let frame = state.placedFrame(of: id), supervisor.target(of: id) != .shown(frame),
                  let element = tracker.element(for: id) else { continue }
            requests.append(.init(id: id, pid: window.pid, element: element, target: .shown(frame), followup: .none))
        }
        guard !requests.isEmpty else { return }
        reflowInFlight = true
        supervisor.apply(requests, focus: nil) { [weak self] in
            guard let self else { return }
            self.reflowInFlight = false
            self.updateDimming()
            if self.reflowPending, let current = self.interaction?.window {
                self.reflowPending = false
                self.reflowLive(around: current)
            }
        }
    }

    /// Mouse released: an edge drag settles the split lines; a title-bar drag swaps with the window
    /// under the pointer, joins another display or snaps back. Every window involved is placed
    /// again so each lands exactly in its cell and apps that refuse their cell are noticed.
    private func finishInteraction() {
        interactionTimer?.invalidate()
        interactionTimer = nil
        guard let done = interaction else { return }
        interaction = nil
        reflowPending = false
        let involved = state.windows[done.window].flatMap { state.workspace($0.workspace)?.windowOrder } ?? []
        if state.isTiled(done.window), let frame = tracker.element(for: done.window)?.frame {
            let resized = done.resized || abs(frame.width - done.start.width) > 1 || abs(frame.height - done.start.height) > 1
            if resized {
                let edges = done.edges.union(FrameMath.movedEdges(from: done.start, to: frame))
                _ = state.resizeTiledWindow(done.window, to: frame, edges: edges)
            } else if !frame.isAlmostEqual(to: done.start) {
                _ = state.dropTiledWindow(done.window, at: ScreenSpace.toAX(NSEvent.mouseLocation))
            }
        }
        for id in involved + [done.window] { supervisor.invalidate(id) }
        commit(.init(layoutChanged: true))
    }

    private func scheduleSettle(_ id: WindowID, after delay: TimeInterval) {
        guard state.windows[id] != nil else { return }
        pendingFrames[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.settleFrame(of: id) }
        pendingFrames[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Looks at a window once it stopped moving. Native full screen takes it out of the layout;
    /// tiled and parked windows that moved on their own go back; free windows the user moved are
    /// fitted into the window area and pushed out of the strip.
    private func settleFrame(of id: WindowID) {
        pendingFrames[id] = nil
        guard let window = state.windows[id], !supervisor.isPlacing(id), let element = tracker.element(for: id) else { return }
        if NSEvent.pressedMouseButtons & 1 != 0 {
            // Never fight the pointer. A tiled window it holds is followed live.
            if isGrabbed(id) {
                if state.isTiled(id), state.isVisible(id) {
                    beginInteraction(with: id)
                    return
                }
                userTouched.insert(id)
            }
            scheduleSettle(id, after: 0.08)
            return
        }
        let fullscreen = element.isFullScreen
        if fullscreen != window.isFullscreen {
            supervisor.invalidate(id)
            state.setFullscreen(id, fullscreen)
            commit(.init(layoutChanged: true))
            return
        }
        guard !window.isSuspended, let frame = element.frame, let request = placementRequest(for: id) else { return }
        let byUser = userTouched.remove(id) != nil
        guard state.isVisible(id) else {
            // Parked, but macOS or the app brought it back.
            supervisor.windowMoved(request, to: frame)
            return
        }
        if state.isTiled(id) {
            settleTiled(id, frame: frame, byUser: byUser, request: request)
            return
        }
        guard case .shown(let placed) = request.target, !frame.isAlmostEqual(to: placed) else { return }

        if let display = state.displayContaining(frame), display != state.workspace(window.workspace)?.display {
            state.moveWindowToActiveWorkspace(id, of: display)
        }
        if let corrected = state.updateFrame(id, to: frame) {
            if corrected.isAlmostEqual(to: placed) {
                // We already asked for this and the app refused (minimum size, character grid...).
                state.updateFrame(id, to: frame, constrain: false)
                supervisor.record(id, at: frame)
            } else {
                supervisor.apply([.init(id: id, pid: window.pid, element: element, target: .shown(corrected), followup: .report)],
                                 focus: nil)
            }
        } else {
            supervisor.record(id, at: frame)
        }
        refreshUI(animated: true)
        scheduleRecoverySave()
    }

    /// The user dropped the window somewhere (a swap, another display, or back) or dragged an edge
    /// without the pointer being noticed; anything else moved it on its own and it goes back.
    private func settleTiled(_ id: WindowID, frame: CGRect, byUser: Bool, request: PlacementSupervisor.Request) {
        guard byUser, case .shown(let placed) = request.target else {
            supervisor.windowMoved(request, to: frame)
            return
        }
        if abs(frame.width - placed.width) > 1 || abs(frame.height - placed.height) > 1 {
            _ = state.resizeTiledWindow(id, to: frame)
        } else {
            _ = state.dropTiledWindow(id, at: ScreenSpace.toAX(NSEvent.mouseLocation))
        }
        // Wherever the window ended up, its (possibly new) cell is applied again.
        supervisor.invalidate(id)
        commit(.init(layoutChanged: true))
    }

    func trackerWindowMinimized(_ id: WindowID, minimized: Bool) {
        supervisor.invalidate(id)
        state.setMinimized(id, minimized)
        hub.setStatus(minimized ? .minimized : .live, for: id)
        commit(.none)
    }

    // MARK: Displays

    private func displaysChanged() {
        state.updateDisplays(Displays.current())
        dimmer.invalidate()
        // Parking spots depend on the display arrangement; re-park everything hidden.
        supervisor.invalidateParked()
        for (display, strip) in strips where state.display(display) == nil {
            strip.close()
            strips[display] = nil
        }
        for (display, band) in bands where state.display(display) == nil {
            band.hide()
            bands[display] = nil
        }
        commit(.init(layoutChanged: true))
    }

    // MARK: Strip UI

    private func scheduleUIRefresh() {
        guard !uiRefreshScheduled else { return }
        uiRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.uiRefreshScheduled = false
            self?.refreshUI(animated: true)
        }
    }

    func refreshUI(animated: Bool) {
        let notice = currentNotice()
        for display in state.displays {
            guard let available = state.availableFrame(for: display.id),
                  let stripFrame = state.stripFrame(for: display.id) else { continue }
            let controller = strips[display.id] ?? makeStrip(for: display.id)
            let model = controller.model
            let previewSize = StripMetrics.previewSize(strip: state.strip, aspect: available.width / max(available.height, 1))
            let cards = state.workspaces(on: display.id).sorted { $0.index < $1.index }.map { ws in
                cardModel(for: ws, in: available)
            }
            if model.notice != notice { model.notice = notice }
            model.update(cards: cards, activeID: state.activeWorkspace[display.id], previewSize: previewSize,
                         position: state.strip.position, animation: animated ? StripMotion.select : nil)
            controller.place(stripFrame)
            updateBand(on: display.id)
        }
        updateCaptureSet()
        updateDimming()
        onChange?()
    }

    /// Overlays follow the frames we placed the windows at.
    private func updateDimming() {
        guard demo == nil else { return }
        dimmer.amount = config.dim.amount
        var targets: [WindowID: CGRect] = [:]
        for id in state.windowsToDim() {
            if let frame = supervisor.frame(of: id) { targets[id] = frame }
        }
        // Re-ordering overlays is a window server round trip per overlay: only on focus or target changes.
        dimmer.update(targets, focus: state.focusedWindow)
    }

    private func makeStrip(for display: DisplayID) -> StripController {
        let model = StripModel(hub: hub)
        model.icon = { [weak self] pid in self?.icon(for: pid) }
        model.onSelect = { [weak self] id in self?.select(id) }
        model.onMoveFocusedWindow = { [weak self] id in self?.perform(.moveWindow(id)) }
        model.onMoveWorkspaceToNextDisplay = { [weak self] in
            guard let self else { return }
            _ = self.state.noteFocusedDisplay(display)
            self.perform(.moveWorkspaceToNextDisplay)
        }
        model.onNoticeAction = { action in
            switch action {
            case .openAccessibility: Permissions.openAccessibilitySettings()
            case .openScreenRecording: Permissions.openScreenRecordingSettings()
            case .openConfig: ConfigStore.reveal()
            }
        }
        model.onVisibleCardsChange = { [weak self] in self?.updateCaptureSet() }
        if state.strip.showsWallpaper {
            WallpaperCache.image(for: display) { [weak model] image in model?.wallpaper = image }
        }
        let controller = StripController(model: model)
        strips[display] = controller
        return controller
    }

    /// Shows the edges of the cards behind the front window when the display's active workspace
    /// is a stack of more than one window.
    private func updateBand(on display: DisplayID) {
        guard let active = state.activeWorkspace[display], let band = state.stackBand(of: active) else {
            bands[display]?.hide()
            return
        }
        let controller = bands[display] ?? makeBand(for: display)
        // The front window's title may change while it is in use; it is read again as it goes behind.
        if let front = state.workspace(active)?.stack.front { cardTitles[front] = nil }
        let cards = band.peeking.compactMap { id -> StackCardModel? in
            guard let window = state.windows[id] else { return nil }
            return StackCardModel(id: id, icon: icon(for: window.pid), app: appName(for: window.pid), title: title(of: id))
        }
        let hint = config.hotkeys.first { $0.command == .focus(.up) }?.combo.description
        controller.model.update(cards: cards, hidden: band.hidden, flipHint: hint)
        controller.show(band.frame)
    }

    private func makeBand(for display: DisplayID) -> StackBandController {
        let controller = StackBandController()
        controller.model.onSelect = { [weak self] id in
            guard let self else { return }
            self.commit(self.state.bringToFront(id))
        }
        bands[display] = controller
        return controller
    }

    private func appName(for pid: pid_t) -> String {
        demo?.appName(for: pid) ?? tracker.application(for: pid)?.localizedName
            ?? NSRunningApplication(processIdentifier: pid)?.localizedName ?? "窗口"
    }

    private func title(of id: WindowID) -> String? {
        if let cached = cardTitles[id] { return cached }
        let title = demo?.title(for: id) ?? tracker.element(for: id)?.title
        if let title { cardTitles[id] = title }
        return title
    }

    private func cardModel(for ws: Workspace, in available: CGRect) -> CardModel {
        let frames = state.placedFrames(in: ws.id)
        let slots = state.previewOrder(of: ws.id).compactMap { id -> SlotModel? in
            guard let window = state.windows[id], let f = frames[id] else { return nil }
            let rect = CGRect(x: (f.minX - available.minX) / available.width, y: (f.minY - available.minY) / available.height,
                              width: f.width / available.width, height: f.height / available.height)
            return SlotModel(id: id, rect: rect, pid: window.pid,
                             status: window.isSuspended ? .minimized : hub.status(for: id))
        }
        return CardModel(id: ws.id, index: ws.index, name: ws.name, layout: ws.layout, slots: slots)
    }

    /// Only windows of cards currently scrolled into view are captured.
    /// Captures follow `PreviewPlan`: other workspaces stream (or get a still when live previews
    /// are off), the workspace on screen is paused, and only cards scrolled into view are captured.
    private func updateCaptureSet() {
        // Windows of a workspace that just left the screen changed while it was active.
        let active = Set(state.activeWorkspace.values)
        for id in lastActiveWorkspaces.subtracting(active) {
            outdatedPreviews.formUnion(state.workspace(id)?.windowOrder ?? [])
        }
        lastActiveWorkspaces = active

        var sizes: [WindowID: CGSize] = [:]
        var visibleCards: Set<WorkspaceID> = []
        for display in state.displays {
            guard let model = strips[display.id]?.model, let available = state.availableFrame(for: display.id) else { continue }
            let scale = (NSScreen.screen(for: display.id)?.backingScaleFactor ?? 2) * model.previewSize.width / available.width
            for ws in state.workspaces(on: display.id) where model.visibleCards.contains(ws.id) {
                visibleCards.insert(ws.id)
                let frames = state.placedFrames(in: ws.id)
                for id in ws.windowOrder {
                    guard let window = state.windows[id], !window.isSuspended, let frame = frames[id] else { continue }
                    sizes[id] = CGSize(width: min(max(frame.width * scale, 48), 720),
                                       height: min(max(frame.height * scale, 48), 720))
                }
            }
        }
        let current = Set(sizes.keys.filter { hub.hasFrame($0) && !outdatedPreviews.contains($0) })
        let plan = PreviewPlan.make(for: state, visibleCards: visibleCards, current: current)
        frames.setDesired(live: sizes.filter { plan.live.contains($0.key) }, still: sizes.filter { plan.still.contains($0.key) })
    }

    /// Recomputed at most once a second: refreshes follow every focus change and settle.
    private func currentNotice() -> StripNotice? {
        guard demo == nil else { return nil }
        let now = Date()
        if let cached = noticeCache, now.timeIntervalSince(cached.at) < 1 { return cached.notice }
        let notice = computeNotice()
        noticeCache = (notice, now)
        return notice
    }

    private func computeNotice() -> StripNotice? {
        if !Permissions.hasAccessibility {
            return StripNotice(text: "需要辅助功能权限才能管理窗口，点按打开设置", symbol: "hand.raised.fill", action: .openAccessibility)
        }
        if !Permissions.hasScreenRecording {
            return StripNotice(text: "需要屏幕录制权限才能显示实时预览，点按打开设置", symbol: "record.circle", action: .openScreenRecording)
        }
        if Permissions.systemStageManagerEnabled {
            return StripNotice(text: "请关闭系统「台前调度」以免与工作区冲突", symbol: "exclamationmark.triangle.fill", action: nil)
        }
        return nil
    }

    func icon(for pid: pid_t) -> CGImage? {
        if let cached = iconCache[pid] { return cached }
        let image = demo?.icon(for: pid) ?? NSRunningApplication(processIdentifier: pid)?.icon
        // Rendered once at the largest size a preview shows (30 pt at 2x), instead of keeping the
        // full multi-resolution icon and converting it on every layer assignment.
        let small = image.flatMap { Self.render($0, pixels: 64) }
        iconCache[pid] = small
        return small
    }

    private static func render(_ image: NSImage, pixels: Int) -> CGImage? {
        guard let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return nil }
        context.interpolationQuality = .high
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        image.draw(in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        return context.makeImage()
    }

    // MARK: Recovery

    private func scheduleRecoverySave() {
        guard demo == nil, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            self.recovery.saveLater(self.state)
        }
    }
}
