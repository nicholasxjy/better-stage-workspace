import CoreGraphics
import Foundation

/// The complete workspace model: a global set of workspaces assigned to displays, an
/// independent active workspace per display, per-window membership and each workspace's layout.
///
/// All methods are pure state transitions. The platform layer reads `isVisible(_:)` and
/// `placedFrame(of:)` to show or park windows and acts on the returned `Transition` for focus changes.
/// In scroll layout the viewport follows focus: whatever gets focus is scrolled into view.
public struct WorkspaceState: Sendable {
    /// How long focus notifications that contradict our own action are treated as echoes.
    public static let echoWindow: TimeInterval = 0.6
    /// Share of a split moved by one `resize` command.
    public static let resizeStep = 0.05
    /// Share of the window area's width a scroll column grows or shrinks by with one `resize` command.
    public static let columnWidthStep = 0.1
    /// Used for tree decisions of a workspace that has no display yet.
    static let fallbackArea = CGRect(x: 0, y: 0, width: 1600, height: 1000)

    public private(set) var workspaces: [Workspace]
    public private(set) var displays: [DisplayInfo]
    public private(set) var activeWorkspace: [DisplayID: WorkspaceID] = [:]
    public private(set) var previousWorkspace: [DisplayID: WorkspaceID] = [:]
    public private(set) var windows: [WindowID: ManagedWindow] = [:]
    public private(set) var focusedWindow: WindowID?
    public private(set) var focusedDisplay: DisplayID?
    public let appRules: [String: AppRoute]
    public let floatRules: [FloatRule]
    public let strip: StripSettings
    public let layout: LayoutSettings
    public let dim: DimSettings

    /// Until this moment, focus on windows outside the active workspaces is ignored.
    private var programmaticUntil: Date = .distantPast
    /// Windows we just moved away whose own focus echo must not pull the user along.
    private var echoUntil: [WindowID: Date] = [:]

    public init(config: ResolvedConfig, displays: [DisplayInfo]) {
        workspaces = config.workspaces.map {
            var ws = Workspace(id: $0.id, index: $0.index, name: $0.name, preferredDisplay: $0.preferredDisplay)
            ws.setInitialLayout($0.layout ?? config.layout.defaultMode, default: config.layout.defaultMode)
            return ws
        }
        appRules = config.appRules
        floatRules = config.floatRules
        strip = config.strip
        layout = config.layout
        dim = config.dim
        self.displays = []
        updateDisplays(displays)
    }

    // MARK: Queries

    public func workspace(_ id: WorkspaceID) -> Workspace? {
        workspaces.first { $0.id == id }
    }

    public func workspaces(on display: DisplayID) -> [Workspace] {
        workspaces.filter { $0.display == display }
    }

    public func display(_ id: DisplayID) -> DisplayInfo? {
        displays.first { $0.id == id }
    }

    public var mainDisplay: DisplayID? {
        (displays.first(where: \.isMain) ?? displays.first)?.id
    }

    /// The display that commands without an explicit workspace act on.
    public var operationDisplay: DisplayID? {
        if let focusedDisplay, display(focusedDisplay) != nil { return focusedDisplay }
        return mainDisplay
    }

    public func isActive(_ workspace: WorkspaceID) -> Bool {
        activeWorkspace.values.contains(workspace)
    }

    /// On screen: in an active workspace and not scrolled out of view.
    public func isVisible(_ window: WindowID) -> Bool {
        guard let managed = windows[window], isActive(managed.workspace) else { return false }
        return !isScrolledOut(window)
    }

    /// A scroll-layout window whose column is out of view, or partly in view but reaching onto
    /// another display. It is parked like the windows of inactive workspaces.
    public func isScrolledOut(_ id: WindowID) -> Bool {
        guard let window = windows[id], let ws = workspace(window.workspace), ws.layout == .scroll,
              let area = area(of: ws.id), let frame = tiledFrames(in: ws.id)[id] else { return false }
        guard area.intersection(frame).width > 1 else { return true }
        return displays.contains { $0.id != ws.display && $0.frame.intersects(frame) }
    }

    public func displayOf(workspace id: WorkspaceID) -> DisplayInfo? {
        workspace(id)?.display.flatMap(display)
    }

    public func availableFrame(for display: DisplayID) -> CGRect? {
        self.display(display).map { StripGeometry.availableFrame(visibleFrame: $0.visibleFrame, settings: strip) }
    }

    public func stripFrame(for display: DisplayID) -> CGRect? {
        self.display(display).map { StripGeometry.stripFrame(visibleFrame: $0.visibleFrame, settings: strip) }
    }

    /// Window area of the display the workspace is assigned to.
    public func area(of workspace: WorkspaceID) -> CGRect? {
        self.workspace(workspace)?.display.flatMap(availableFrame)
    }

    /// Where the window appears while its workspace is active: its tree cell, or its free frame.
    public func placedFrame(of id: WindowID) -> CGRect? {
        guard let window = windows[id] else { return nil }
        return tiledFrames(in: window.workspace)[id] ?? window.frame
    }

    public func placedFrames(in workspace: WorkspaceID) -> [WindowID: CGRect] {
        guard let ws = self.workspace(workspace) else { return [:] }
        var frames = tiledFrames(in: workspace)
        for id in ws.windowOrder where frames[id] == nil { frames[id] = windows[id]?.frame }
        return frames
    }

    /// Back-to-front stacking for previews. Suspended (minimized, hidden or full-screen) windows go
    /// behind everything: they have no cell and show only a last frame or icon, which must not cover
    /// live content. Tiled windows come next, floating ones last, each group oldest focus first.
    public func previewOrder(of workspace: WorkspaceID) -> [WindowID] {
        guard let ws = self.workspace(workspace) else { return [] }
        let backToFront = Array(ws.windowOrder.reversed())
        let suspended = backToFront.filter { windows[$0]?.isSuspended == true }
        let shown = backToFront.filter { windows[$0]?.isSuspended == false }
        return suspended + shown.filter(isTiled) + shown.filter { !isTiled($0) }
    }

    /// Windows to dim: on each display, those of apps other than the one in front there — the
    /// focused window's app on the display with keyboard focus, the most recently focused window's
    /// app elsewhere. Nothing is dimmed while no window has focus.
    public func windowsToDim() -> Set<WindowID> {
        guard dim.enabled, let focused = focusedWindow, let focusedPID = windows[focused]?.pid else { return [] }
        var result: Set<WindowID> = []
        for (display, active) in activeWorkspace {
            guard let ws = workspace(active) else { continue }
            let shown = ws.windowOrder.filter { windows[$0]?.isSuspended == false && isVisible($0) }
            let keep = display == focusedDisplay ? focusedPID : shown.first.flatMap { windows[$0]?.pid }
            result.formUnion(shown.filter { windows[$0]?.pid != keep })
        }
        return result
    }

    /// True for windows placed by their workspace's BSP tree or scroll columns.
    public func isTiled(_ id: WindowID) -> Bool {
        guard let window = windows[id], let ws = workspace(window.workspace) else { return false }
        return ws.tiles(id)
    }

    private func tiledFrames(in id: WorkspaceID) -> [WindowID: CGRect] {
        guard let ws = workspace(id), let area = area(of: id) else { return [:] }
        let gap = CGFloat(layout.innerGap)
        switch ws.layout {
        case .bsp: return ws.tree.frames(in: area, gap: gap)
        case .scroll: return ws.columns.frames(in: area, gap: gap)
        case .float: return [:]
        }
    }

    private var operationWorkspace: WorkspaceID? {
        operationDisplay.flatMap { activeWorkspace[$0] }
    }

    /// The focused window, when it is tiled in an active workspace.
    private var focusedTiled: (window: WindowID, workspace: WorkspaceID)? {
        guard let id = focusedWindow, let window = windows[id], isActive(window.workspace), isTiled(id) else { return nil }
        return (id, window.workspace)
    }

    private func shouldFloat(_ descriptor: WindowDescriptor) -> Bool {
        !descriptor.isResizable || floatRules.contains { $0.matches(bundleID: descriptor.bundleID, title: descriptor.title) }
    }

    /// Display whose area contains most of the rectangle.
    public func displayContaining(_ rect: CGRect) -> DisplayID? {
        let scored = displays.map { d -> (DisplayID, CGFloat) in
            let i = d.frame.intersection(rect)
            return (d.id, i.isNull ? 0 : i.width * i.height)
        }
        if let best = scored.max(by: { $0.1 < $1.1 }), best.1 > 0 { return best.0 }
        let center = FrameMath.center(rect)
        return displays.min {
            hypot(FrameMath.center($0.frame).x - center.x, FrameMath.center($0.frame).y - center.y)
                < hypot(FrameMath.center($1.frame).x - center.x, FrameMath.center($1.frame).y - center.y)
        }?.id
    }

    // MARK: Commands

    public mutating func perform(_ command: Command, now: Date) -> Transition {
        switch command {
        case .switchTo(let id): return switchTo(id, now: now)
        case .switchNext: return switchRelative(by: 1, now: now)
        case .switchPrevious: return switchRelative(by: -1, now: now)
        case .backAndForth:
            guard let d = operationDisplay, let previous = previousWorkspace[d],
                  workspace(previous)?.display == d else { return .none }
            return switchTo(previous, now: now)
        case .moveWindow(let id): return moveFocusedWindow(to: id, now: now)
        case .moveWindowAndFollow(let id): return moveFocusedWindowAndFollow(to: id, now: now)
        case .moveWorkspaceToNextDisplay: return moveActiveWorkspaceToNextDisplay(now: now)
        case .focus(let direction): return focus(direction)
        case .swap(let direction): return swapFocused(direction)
        case .resize(let step): return resizeFocused(step)
        case .balance: return balance()
        case .rotate: return rotateFocused()
        case .toggleLayout: return toggleLayout()
        case .setLayout(let mode): return setLayout(mode)
        case .toggleFloat: return toggleFloat()
        case .consumeOrExpel(let direction): return consumeOrExpelFocused(direction)
        case .cycleColumnWidth: return cycleFocusedColumnWidth()
        }
    }

    /// Activates the workspace on the display it belongs to and moves keyboard focus there.
    /// Never moves the workspace to another display.
    public mutating func switchTo(_ id: WorkspaceID, now: Date) -> Transition {
        guard let ws = workspace(id), let d = ws.display else { return .none }
        let changed = activeWorkspace[d] != id
        if changed {
            previousWorkspace[d] = activeWorkspace[d]
            activeWorkspace[d] = id
            programmaticUntil = now.addingTimeInterval(Self.echoWindow)
        }
        focusedDisplay = d
        let target = ws.windowOrder.first { windows[$0]?.isSuspended == false }
        if let target { focusedWindow = target }
        let scrolled = reveal(target)
        return Transition(layoutChanged: changed || scrolled, focusWindow: target, focusDisplay: d)
    }

    private mutating func switchRelative(by offset: Int, now: Date) -> Transition {
        guard let d = operationDisplay, let current = activeWorkspace[d] else { return .none }
        let list = workspaces(on: d)
        guard list.count > 1, let i = list.firstIndex(where: { $0.id == current }) else { return .none }
        let next = list[(i + offset + list.count) % list.count]
        return switchTo(next.id, now: now)
    }

    /// Sends the focused window to another workspace. The user stays where they are and no
    /// display changes its active workspace.
    public mutating func moveFocusedWindow(to target: WorkspaceID, now: Date) -> Transition {
        guard let id = focusedWindow, let window = windows[id], window.workspace != target,
              let targetWorkspace = workspace(target), let targetDisplay = targetWorkspace.display else { return .none }
        let source = window.workspace
        let sourceDisplay = workspace(source)?.display

        untile(id, from: source)
        removeFromOrder(id, in: source)
        insertInOrder(id, in: target, atFront: true)
        windows[id]?.workspace = target
        tile(id)
        if let sourceDisplay, sourceDisplay != targetDisplay,
           let from = availableFrame(for: sourceDisplay), let to = availableFrame(for: targetDisplay) {
            windows[id]?.frame = FrameMath.remap(window.frame, from: from, to: to)
        }
        echoUntil[id] = now.addingTimeInterval(Self.echoWindow)
        reveal(id)

        let next = workspace(source)?.windowOrder.first { windows[$0]?.isSuspended == false }
        focusedWindow = next
        reveal(next)
        return Transition(layoutChanged: true, focusWindow: next, focusDisplay: sourceDisplay)
    }

    /// Sends the focused window to another workspace, then switches there and focuses it.
    public mutating func moveFocusedWindowAndFollow(to target: WorkspaceID, now: Date) -> Transition {
        guard let id = focusedWindow, moveFocusedWindow(to: target, now: now) != .none else { return .none }
        echoUntil[id] = nil
        var transition = switchTo(target, now: now)
        focusedWindow = id
        transition.focusWindow = id
        transition.layoutChanged = true
        return transition
    }

    /// The user dragged a visible window onto another display: it joins the workspace shown there.
    /// The caller keeps the window's on-screen frame; nothing becomes hidden.
    public mutating func moveWindowToActiveWorkspace(_ id: WindowID, of display: DisplayID) {
        guard let window = windows[id], let target = activeWorkspace[display], target != window.workspace else { return }
        untile(id, from: window.workspace)
        removeFromOrder(id, in: window.workspace)
        insertInOrder(id, in: target, atFront: true)
        windows[id]?.workspace = target
        tile(id)
        if focusedWindow == id { focusedDisplay = display }
    }

    public mutating func moveActiveWorkspaceToNextDisplay(now: Date) -> Transition {
        guard displays.count > 1, let source = operationDisplay, let moving = activeWorkspace[source] else { return .none }
        let remaining = workspaces(on: source).filter { $0.id != moving }
        guard let replacement = remaining.first(where: { $0.id == previousWorkspace[source] }) ?? remaining.first
        else { return .none }
        let ordered = orderedDisplays
        guard let i = ordered.firstIndex(of: source) else { return .none }
        let target = ordered[(i + 1) % ordered.count]

        relocate(moving, to: target)
        activeWorkspace[source] = replacement.id
        previousWorkspace[source] = nil
        previousWorkspace[target] = activeWorkspace[target]
        activeWorkspace[target] = moving
        programmaticUntil = now.addingTimeInterval(Self.echoWindow)
        focusedDisplay = target
        let focus = workspace(moving)?.windowOrder.first
        return Transition(layoutChanged: true, focusWindow: focus, focusDisplay: target)
    }

    // MARK: Window lifecycle

    /// Initial membership of a newly created window: app rule first, otherwise the active
    /// workspace of the display with keyboard focus. Known windows keep their membership.
    public mutating func assignNewWindow(_ descriptor: WindowDescriptor, now: Date) -> Transition {
        guard windows[descriptor.id] == nil else { return .none }
        let route = descriptor.bundleID.flatMap { appRules[$0] }.flatMap { workspace($0.workspace) != nil ? $0 : nil }
        guard let target = route?.workspace ?? operationWorkspace else { return .none }
        insert(descriptor, into: target, atFront: true, floating: shouldFloat(descriptor))
        reveal(descriptor.id)

        guard !isActive(target) else { return Transition(layoutChanged: isTiled(descriptor.id)) }
        if route?.follow == true {
            var transition = switchTo(target, now: now)
            focusedWindow = descriptor.id
            transition.focusWindow = descriptor.id
            return transition
        }
        // Routed away: keep the user here and hand focus back to the current workspace.
        echoUntil[descriptor.id] = now.addingTimeInterval(Self.echoWindow)
        let back = operationDisplay.flatMap { activeWorkspace[$0] }.flatMap { workspace($0) }?
            .windowOrder.first { windows[$0]?.isSuspended == false }
        return Transition(layoutChanged: true, focusWindow: back)
    }

    /// Windows discovered at startup are not "new": no app rule is applied. Their frame is only a
    /// free-layout position when they float or their workspace uses free layout; a tiled window's
    /// frame is a leftover of some earlier layout, so leaving BSP keeps it in its cell.
    public mutating func adoptExistingWindow(_ descriptor: WindowDescriptor, workspaceHint: WorkspaceID?,
                                             floating: Bool? = nil, hasFloatFrame: Bool? = nil) {
        guard windows[descriptor.id] == nil else { return }
        let fromHint = workspaceHint.flatMap { workspace($0) }?.id
        let d = displayContaining(descriptor.frame) ?? mainDisplay
        guard let target = fromHint ?? d.flatMap({ activeWorkspace[$0] }) else { return }
        insert(descriptor, into: target, atFront: false, floating: floating ?? shouldFloat(descriptor),
               hasFloatFrame: hasFloatFrame)
    }

    public mutating func removeWindow(_ id: WindowID, now: Date) -> Transition {
        guard let window = windows[id] else { return .none }
        untile(id, from: window.workspace)
        windows[id] = nil
        removeFromOrder(id, in: window.workspace)
        echoUntil[id] = nil
        // The app usually focuses one of its remaining windows, possibly a parked one.
        programmaticUntil = now.addingTimeInterval(Self.echoWindow)
        guard focusedWindow == id else { return .none }
        focusedWindow = nil
        let next = isActive(window.workspace)
            ? workspace(window.workspace)?.windowOrder.first { windows[$0]?.isSuspended == false }
            : nil
        focusedWindow = next
        return Transition(layoutChanged: reveal(next), focusWindow: next)
    }

    /// Focus notification from the system (click, Dock, ⌘Tab, app-internal changes).
    /// Activating a window in an inactive workspace switches to that workspace on its display.
    public mutating func noteFocus(_ id: WindowID, now: Date) -> Transition {
        guard let window = windows[id], let ws = workspace(window.workspace), let d = ws.display else { return .none }
        if let until = echoUntil[id] {
            if now < until { return .none }
            echoUntil[id] = nil
        }
        let active = activeWorkspace[d] == ws.id
        if !active, now < programmaticUntil { return .none }

        focusedWindow = id
        focusedDisplay = d
        removeFromOrder(id, in: ws.id)
        insertInOrder(id, in: ws.id, atFront: true)
        // Focus on a window scrolled out of view (⌘Tab, a click on its visible part) brings it in.
        let scrolled = reveal(id)
        guard !active else { return Transition(layoutChanged: scrolled, focusDisplay: d) }
        previousWorkspace[d] = activeWorkspace[d]
        activeWorkspace[d] = ws.id
        return Transition(layoutChanged: true, focusWindow: id, focusDisplay: d)
    }

    /// Focus moved to something without a managed window (desktop, menu, our strip).
    public mutating func noteFocusedDisplay(_ display: DisplayID) -> Transition {
        guard self.display(display) != nil else { return .none }
        focusedDisplay = display
        return .none
    }

    /// Minimized windows leave the tree and are inserted again when restored.
    public mutating func setMinimized(_ id: WindowID, _ minimized: Bool) {
        guard windows[id] != nil else { return }
        windows[id]?.isMinimized = minimized
        retile(id)
    }

    /// Windows of a hidden app (⌘H) leave the tree like minimized ones and are inserted again
    /// when the app is shown, instead of leaving empty cells behind.
    public mutating func setAppHidden(pid: Int32, _ hidden: Bool) {
        for id in windows.keys.sorted() where windows[id]?.pid == pid {
            windows[id]?.isAppHidden = hidden
            retile(id)
        }
    }

    /// Native full screen takes a window to a Space of its own; its cell is given back meanwhile.
    public mutating func setFullscreen(_ id: WindowID, _ fullscreen: Bool) {
        guard windows[id] != nil else { return }
        windows[id]?.isFullscreen = fullscreen
        retile(id)
    }

    /// Records a user move/resize of a visible window. Returns the corrected frame when the window
    /// reached into the strip or was zoomed/tiled against the whole screen (see `FrameMath.fit`).
    /// `constrain: false` stores the frame as is, for apps that refuse the corrected size.
    @discardableResult
    public mutating func updateFrame(_ id: WindowID, to frame: CGRect, constrain: Bool = true) -> CGRect? {
        guard let window = windows[id], let d = workspace(window.workspace)?.display,
              let info = display(d), let available = availableFrame(for: d) else { return nil }
        let accepted = constrain
            ? FrameMath.fit(frame, visible: info.visibleFrame, available: available, position: strip.position,
                            previous: window.frame)
            : frame
        windows[id]?.frame = accepted
        windows[id]?.hasFloatFrame = true
        return accepted == frame ? nil : accepted
    }

    // MARK: Layout

    /// Switches the operation display's active workspace between free layout and the tiling
    /// layout it last used.
    public mutating func toggleLayout() -> Transition {
        guard let ws = operationWorkspace.flatMap(workspace) else { return .none }
        return setLayout(ws.layout == .float ? ws.tilingLayout : .float)
    }

    /// Switches the operation display's active workspace to a layout. Windows that never had a
    /// free position keep their tiled one in free layout; a tiling layout reuses its tree or
    /// columns and adds the other windows in on-screen order, left to right.
    public mutating func setLayout(_ mode: LayoutMode) -> Transition {
        guard let id = operationWorkspace, let ws = workspace(id), ws.layout != mode else { return .none }
        let placed = placedFrames(in: id)
        if mode == .float {
            let area = area(of: id)
            for (window, frame) in tiledFrames(in: id) where windows[window]?.hasFloatFrame == false {
                // Columns scrolled out of view come back inside the window area.
                windows[window]?.frame = area.map { FrameMath.clamp(frame, to: $0) } ?? frame
                windows[window]?.hasFloatFrame = true
            }
        }
        modify(id) {
            $0.layout = mode
            if mode.isTiling { $0.tilingLayout = mode }
        }
        rebuildTiling(of: id, order: placed)
        if let focused = focusedWindow, windows[focused]?.workspace == id { reveal(focused) }
        return Transition(layoutChanged: true)
    }

    /// Floats the focused window above the tiled ones, centred on its cell, or tiles it again.
    public mutating func toggleFloat() -> Transition {
        guard let id = focusedWindow, let window = windows[id], isActive(window.workspace),
              let ws = workspace(window.workspace), ws.layout.isTiling else { return .none }
        if window.isFloating {
            windows[id]?.isFloating = false
            tile(id)
            reveal(id)
        } else {
            guard let cell = tiledFrames(in: ws.id)[id], let area = area(of: ws.id) else { return .none }
            let size = CGSize(width: max(cell.width * 0.8, area.width * 0.4), height: max(cell.height * 0.8, area.height * 0.45))
            float(id, centeredOn: cell, size: size, in: area)
        }
        return Transition(layoutChanged: true)
    }

    /// The app refused the cell (minimum size): float the window at its own size on that cell.
    public mutating func floatWindowRefusingCell(_ id: WindowID, actualSize: CGSize) -> Bool {
        guard let window = windows[id], let cell = tiledFrames(in: window.workspace)[id],
              let area = area(of: window.workspace) else { return false }
        float(id, centeredOn: cell, size: actualSize, in: area)
        return true
    }

    /// The app refused the cell of a scroll column only for being too narrow: the column widens
    /// to the window's width, if that fits the window area.
    public mutating func widenColumnRefusingCell(_ id: WindowID, actualSize: CGSize) -> Bool {
        guard let window = windows[id], let ws = workspace(window.workspace), ws.layout == .scroll,
              let cell = tiledFrames(in: ws.id)[id], let area = area(of: ws.id),
              actualSize.height <= cell.height + PlacementCheck.tolerance,
              actualSize.width <= area.width else { return false }
        let gap = CGFloat(layout.innerGap)
        var widened = false
        modify(ws.id) {
            widened = $0.columns.setWidth(of: id, to: Double((actualSize.width + gap) / (area.width + gap)))
            $0.columns.reveal(id)
        }
        return widened
    }

    private mutating func float(_ id: WindowID, centeredOn cell: CGRect, size: CGSize, in area: CGRect) {
        guard let window = windows[id] else { return }
        untile(id, from: window.workspace)
        windows[id]?.isFloating = true
        windows[id]?.hasFloatFrame = true
        windows[id]?.frame = FrameMath.clamp(CGRect(x: cell.midX - size.width / 2, y: cell.midY - size.height / 2,
                                                    width: size.width, height: size.height), to: area)
    }

    /// Moves keyboard focus to the nearest window in a direction, in any layout. In scroll layout
    /// a tiled window moves along its columns, scrolling the next one into view.
    public mutating func focus(_ direction: Direction) -> Transition {
        guard let wsID = operationWorkspace, let ws = workspace(wsID) else { return .none }
        let target: WindowID?
        if ws.layout == .scroll, let current = focusedWindow, ws.columns.contains(current) {
            target = ws.columns.neighbor(of: current, toward: direction, recentFirst: ws.windowOrder)
        } else {
            let frames = placedFrames(in: wsID).filter { windows[$0.key]?.isSuspended == false }
            if let current = focusedWindow, frames[current] != nil {
                target = FrameMath.neighbor(of: current, in: frames, toward: direction, recentFirst: ws.windowOrder)
            } else {
                target = ws.windowOrder.first { frames[$0] != nil }
            }
        }
        guard let target else { return .none }
        focusedWindow = target
        removeFromOrder(target, in: wsID)
        insertInOrder(target, in: wsID, atFront: true)
        return Transition(layoutChanged: reveal(target), focusWindow: target, focusDisplay: ws.display)
    }

    /// BSP: swaps with the neighbour in that direction. Scroll: left and right move the column,
    /// up and down move the window inside its column.
    private mutating func swapFocused(_ direction: Direction) -> Transition {
        guard let (id, wsID) = focusedTiled, let ws = workspace(wsID) else { return .none }
        var changed = false
        switch ws.layout {
        case .scroll:
            let step = direction == .left || direction == .up ? -1 : 1
            modify(wsID) {
                changed = direction == .left || direction == .right
                    ? $0.columns.moveColumn(of: id, by: step)
                    : $0.columns.moveInColumn(id, by: step)
                $0.columns.reveal(id)
            }
        case .bsp:
            guard let other = FrameMath.neighbor(of: id, in: tiledFrames(in: wsID), toward: direction,
                                                 recentFirst: ws.windowOrder) else { return .none }
            modify(wsID) { $0.tree.swap(id, other) }
            changed = true
        case .float:
            break
        }
        return changed ? Transition(layoutChanged: true) : .none
    }

    /// BSP: moves the focused window's split. Scroll: widens or narrows its column.
    private mutating func resizeFocused(_ step: ResizeStep) -> Transition {
        guard let (id, wsID) = focusedTiled, let ws = workspace(wsID) else { return .none }
        let sign = step == .grow ? 1.0 : -1.0
        var changed = false
        modify(wsID) {
            switch ws.layout {
            case .scroll:
                changed = $0.columns.adjustWidth(of: id, by: sign * Self.columnWidthStep)
                $0.columns.reveal(id)
            case .bsp: changed = $0.tree.adjustRatio(of: id, by: sign * Self.resizeStep)
            case .float: break
            }
        }
        return changed ? Transition(layoutChanged: true) : .none
    }

    private mutating func rotateFocused() -> Transition {
        guard let (id, wsID) = focusedTiled, workspace(wsID)?.layout == .bsp else { return .none }
        var changed = false
        modify(wsID) { changed = $0.tree.rotate(around: id) }
        return changed ? Transition(layoutChanged: true) : .none
    }

    /// BSP: equal splits. Scroll: every column back to the default width.
    private mutating func balance() -> Transition {
        guard let id = operationWorkspace, let ws = workspace(id) else { return .none }
        switch ws.layout {
        case .bsp where !ws.tree.isEmpty: modify(id) { $0.tree.balance() }
        case .scroll where !ws.columns.isEmpty: modify(id) { $0.columns.balance() }
        default: return .none
        }
        reveal(focusedWindow)
        return Transition(layoutChanged: true)
    }

    private mutating func consumeOrExpelFocused(_ direction: Direction) -> Transition {
        guard let (id, wsID) = focusedTiled, workspace(wsID)?.layout == .scroll,
              direction == .left || direction == .right else { return .none }
        var changed = false
        modify(wsID) {
            changed = $0.columns.consumeOrExpel(id, toward: direction == .left ? -1 : 1)
            $0.columns.reveal(id)
        }
        return changed ? Transition(layoutChanged: true) : .none
    }

    private mutating func cycleFocusedColumnWidth() -> Transition {
        guard let (id, wsID) = focusedTiled, workspace(wsID)?.layout == .scroll else { return .none }
        var changed = false
        modify(wsID) {
            changed = $0.columns.cycleWidth(of: id)
            $0.columns.reveal(id)
        }
        return changed ? Transition(layoutChanged: true) : .none
    }

    public enum TiledDrop: Equatable, Sendable {
        case swapped(with: WindowID)
        case movedToDisplay(DisplayID)
        case snappedBack
    }

    /// The user released a dragged tiled window with the pointer at `point`.
    public mutating func dropTiledWindow(_ id: WindowID, at point: CGPoint) -> TiledDrop {
        guard let window = windows[id], isTiled(id) else { return .snappedBack }
        let frames = tiledFrames(in: window.workspace)
        // Columns scrolled out of view are not under the pointer, whatever their frame.
        if let other = frames.keys.sorted().first(where: { $0 != id && isVisible($0) && frames[$0]!.contains(point) }) {
            modify(window.workspace) {
                $0.tree.swap(id, other)
                $0.columns.swap(id, other)
            }
            return .swapped(with: other)
        }
        let home = workspace(window.workspace)?.display
        if let target = displays.first(where: { $0.frame.contains(point) })?.id, target != home, activeWorkspace[target] != nil {
            if let from = home.flatMap(availableFrame), let to = availableFrame(for: target) {
                windows[id]?.frame = FrameMath.remap(window.frame, from: from, to: to)
            }
            moveWindowToActiveWorkspace(id, of: target)
            return .movedToDisplay(target)
        }
        return .snappedBack
    }

    /// The user dragged an edge of a tiled window; the matching split lines or column width follow it.
    public mutating func resizeTiledWindow(_ id: WindowID, to frame: CGRect) -> Bool {
        guard let window = windows[id], let current = tiledFrames(in: window.workspace)[id] else { return false }
        return resizeTiledWindow(id, to: frame, edges: FrameMath.movedEdges(from: current, to: frame, tolerance: 1))
    }

    /// The user is dragging these edges of a tiled window; only their split lines follow, so an
    /// edge the window never quite filled (character grid) does not move its neighbours. In scroll
    /// layout the column takes the window's width and the dragged side moves.
    public mutating func resizeTiledWindow(_ id: WindowID, to frame: CGRect, edges: Set<Direction>) -> Bool {
        guard let window = windows[id], let ws = workspace(window.workspace), ws.tiles(id),
              let area = area(of: window.workspace) else { return false }
        let gap = CGFloat(layout.innerGap)
        var changed = false
        modify(window.workspace) {
            switch ws.layout {
            case .scroll:
                guard edges.contains(.left) || edges.contains(.right) else { return }
                changed = $0.columns.setWidth(of: id, to: Double((frame.width + gap) / (area.width + gap)),
                                              keepingRightEdge: edges.contains(.left) && !edges.contains(.right))
            case .bsp:
                changed = $0.tree.resize(id, edges: edges, to: frame, in: area, gap: gap)
            case .float:
                break
            }
        }
        return changed
    }

    /// Applies a saved layout. Windows that are gone or elsewhere are dropped from the tree and
    /// columns, and tiling windows missing from them are added.
    public mutating func restoreLayout(of id: WorkspaceID, mode: LayoutMode, tree: BSPTree,
                                       columns: ScrollColumns = ScrollColumns(), tilingLayout: LayoutMode? = nil) {
        guard let ws = workspace(id) else { return }
        let members = Set(ws.windowOrder.filter(wantsTile))
        modify(id) {
            $0.layout = mode
            if let tiling = tilingLayout ?? (mode.isTiling ? mode : nil), tiling.isTiling { $0.tilingLayout = tiling }
            $0.tree = tree
            $0.tree.prune(keeping: members)
            $0.columns = columns
            $0.columns.prune(keeping: members)
        }
        rebuildTiling(of: id)
    }

    // MARK: Displays

    public mutating func updateDisplays(_ newDisplays: [DisplayInfo]) {
        let oldAvailable = Dictionary(uniqueKeysWithValues: displays.map {
            ($0.id, StripGeometry.availableFrame(visibleFrame: $0.visibleFrame, settings: strip))
        })
        let previouslyPresent = Set(displays.map(\.id))
        displays = newDisplays
        let present = Set(newDisplays.map(\.id))
        guard let main = mainDisplay else {
            activeWorkspace = [:]
            return
        }

        for d in activeWorkspace.keys where !present.contains(d) {
            activeWorkspace[d] = nil
            previousWorkspace[d] = nil
        }
        if let focusedDisplay, !present.contains(focusedDisplay) { self.focusedDisplay = nil }

        // A preferred display reclaims its workspaces when it (re)connects, unless they are on screen elsewhere.
        for ws in workspaces {
            let preferred = ws.preferredDisplay?.resolve(in: newDisplays)
            let current = ws.display.flatMap { present.contains($0) ? $0 : nil }
            let target: DisplayID
            if let preferred, preferred != current, !previouslyPresent.contains(preferred), !isActive(ws.id) {
                target = preferred
            } else if let current {
                target = current
            } else {
                target = preferred ?? main
            }
            if ws.display != target {
                let from = ws.display.flatMap { oldAvailable[$0] }
                relocate(ws.id, to: target, previousArea: from)
            }
        }

        // Every display needs a workspace: borrow an unpinned one, or create one.
        for d in orderedDisplays where workspaces(on: d).isEmpty {
            let donor = workspaces.reversed().first { ws in
                ws.preferredDisplay == nil && !isActive(ws.id)
                    && ws.display.map { workspaces(on: $0).count > 1 } == true
            }
            if let donor {
                relocate(donor.id, to: d, previousArea: donor.display.flatMap { oldAvailable[$0] ?? availableFrame(for: $0) })
            } else {
                let index = workspaces.count + 1
                var ws = Workspace(id: WorkspaceID((workspaces.map(\.id.rawValue).max() ?? 0) + 1),
                                   index: index, name: nil, preferredDisplay: nil)
                ws.display = d
                ws.setInitialLayout(layout.defaultMode, default: layout.defaultMode)
                workspaces.append(ws)
            }
        }

        for d in present {
            if let active = activeWorkspace[d], workspace(active)?.display == d { continue }
            activeWorkspace[d] = workspaces(on: d).first?.id
        }
        for (d, previous) in previousWorkspace where workspace(previous)?.display != d {
            previousWorkspace[d] = nil
        }
    }

    private var orderedDisplays: [DisplayID] {
        displays.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }.map(\.id)
    }

    /// Assigns a workspace to a display and maps its windows into the new available area.
    private mutating func relocate(_ id: WorkspaceID, to display: DisplayID, previousArea: CGRect? = nil) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        let from = previousArea ?? workspaces[i].display.flatMap { availableFrame(for: $0) }
        workspaces[i].display = display
        guard let to = availableFrame(for: display) else { return }
        for windowID in workspaces[i].windowOrder {
            guard let frame = windows[windowID]?.frame else { continue }
            windows[windowID]?.frame = from.map { FrameMath.remap(frame, from: $0, to: to) } ?? FrameMath.clamp(frame, to: to)
        }
    }

    // MARK: Membership helpers

    private mutating func insert(_ descriptor: WindowDescriptor, into target: WorkspaceID, atFront: Bool,
                                 floating: Bool, hasFloatFrame: Bool? = nil) {
        var frame = descriptor.frame
        if let d = workspace(target)?.display, let area = availableFrame(for: d) {
            if let source = displayContaining(frame), let info = display(source), let sourceArea = availableFrame(for: source) {
                // Fit against the display the window opened on, then carry it over if it was routed elsewhere.
                frame = FrameMath.fit(frame, visible: info.visibleFrame, available: sourceArea, position: strip.position)
                frame = source == d ? FrameMath.clamp(frame, to: area) : FrameMath.remap(frame, from: sourceArea, to: area)
            } else {
                frame = FrameMath.clamp(frame, to: area)
            }
        }
        var managed = ManagedWindow(id: descriptor.id, pid: descriptor.pid, bundleID: descriptor.bundleID,
                                    workspace: target, frame: frame)
        managed.isFloating = floating
        managed.hasFloatFrame = hasFloatFrame ?? (floating || workspace(target)?.layout == .float)
        windows[descriptor.id] = managed
        insertInOrder(descriptor.id, in: target, atFront: atFront)
        tile(descriptor.id)
    }

    // MARK: Tiling helpers

    private mutating func modify(_ id: WorkspaceID, _ body: (inout Workspace) -> Void) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        body(&workspaces[i])
    }

    /// Whether the window belongs in a BSP tree or scroll columns right now.
    private func wantsTile(_ id: WindowID) -> Bool {
        guard let window = windows[id] else { return false }
        return !window.isFloating && !window.isSuspended
    }

    /// Puts the window into its tree or columns or takes it out, after one of the reasons changed.
    private mutating func retile(_ id: WindowID) {
        guard let window = windows[id] else { return }
        if wantsTile(id) { tile(id) } else { untile(id, from: window.workspace) }
    }

    /// Adds the window to its tiling workspace next to the most recently focused tiled window:
    /// splitting its BSP cell, or in a new column right of its column.
    private mutating func tile(_ id: WindowID) {
        guard wantsTile(id), let window = windows[id], let ws = workspace(window.workspace), ws.layout.isTiling,
              !ws.tiles(id) else { return }
        insertTiled(id, in: ws.id, nextTo: ws.windowOrder.first { $0 != id && ws.tiles($0) })
    }

    /// Out of both the tree and the columns, whichever the workspace uses now.
    private mutating func untile(_ id: WindowID, from workspace: WorkspaceID) {
        modify(workspace) {
            $0.tree.remove(id)
            $0.columns.remove(id)
        }
    }

    private mutating func insertTiled(_ id: WindowID, in workspace: WorkspaceID, nextTo target: WindowID?) {
        let area = self.area(of: workspace) ?? Self.fallbackArea
        let gap = CGFloat(layout.innerGap)
        modify(workspace) {
            switch $0.layout {
            case .bsp: $0.tree.insert(id, splitting: target, in: area, gap: gap)
            case .scroll: $0.columns.insert(id, after: target)
            case .float: break
            }
        }
    }

    /// Keeps the tree or columns of the current layout for windows that still tile, then adds the
    /// others left to right, top to bottom by `order` (their free frames by default).
    private mutating func rebuildTiling(of id: WorkspaceID, order: [WindowID: CGRect] = [:]) {
        guard let ws = workspace(id), ws.layout.isTiling else { return }
        let eligible = ws.windowOrder.filter(wantsTile)
        modify(id) {
            $0.tree.prune(keeping: Set(eligible))
            $0.columns.prune(keeping: Set(eligible))
        }
        let missing = eligible.filter { workspace(id)?.tiles($0) == false }.sorted { a, b in
            let fa = order[a] ?? windows[a]?.frame ?? .zero, fb = order[b] ?? windows[b]?.frame ?? .zero
            return (fa.minX, fa.minY, a.rawValue) < (fb.minX, fb.minY, b.rawValue)
        }
        var previous: WindowID?
        for window in missing {
            insertTiled(window, in: id, nextTo: previous)
            previous = window
        }
    }

    /// Scrolls the window's workspace so its column is in view; true when the viewport moved.
    @discardableResult
    private mutating func reveal(_ id: WindowID?) -> Bool {
        guard let id, let window = windows[id], workspace(window.workspace)?.layout == .scroll else { return false }
        var moved = false
        modify(window.workspace) { moved = $0.columns.reveal(id) }
        return moved
    }

    private mutating func insertInOrder(_ window: WindowID, in id: WorkspaceID, atFront: Bool) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces[i].windowOrder.removeAll { $0 == window }
        if atFront { workspaces[i].windowOrder.insert(window, at: 0) } else { workspaces[i].windowOrder.append(window) }
    }

    private mutating func removeFromOrder(_ window: WindowID, in id: WorkspaceID) {
        guard let i = workspaces.firstIndex(where: { $0.id == id }) else { return }
        workspaces[i].windowOrder.removeAll { $0 == window }
    }
}
