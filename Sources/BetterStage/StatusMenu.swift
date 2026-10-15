import AppKit
import WorkspaceCore

/// Menu bar entry showing the current workspace and its layout; the menu holds the workspace
/// overview, layout, recovery and configuration actions.
@MainActor
final class StatusMenu: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let coordinator: Coordinator
    private let menu = NSMenu()
    /// Symbol and title on the button now; refreshes follow every UI update, most change nothing.
    private var shownTitle: (symbol: String, title: String)?

    init(coordinator: Coordinator) {
        self.coordinator = coordinator
        super.init()
        item.button?.imagePosition = .imageLeading
        menu.delegate = self
        item.menu = menu
        coordinator.onChange = { [weak self] in self?.refreshTitle() }
        refreshTitle()
    }

    /// "代码 · BSP" for the active workspace of the display with keyboard focus.
    func refreshTitle() {
        let state = coordinator.state
        guard let button = item.button else { return }
        guard let ws = state.operationDisplay.flatMap({ state.activeWorkspace[$0] }).flatMap(state.workspace) else {
            let symbol = "square.stack.3d.up.fill"
            guard shownTitle?.symbol != symbol || shownTitle?.title != "" else { return }
            shownTitle = (symbol, "")
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Better Stage")
            button.title = ""
            return
        }
        let symbol = ws.layout.symbolName
        let title = " \(ws.label) · \(ws.layout.title)"
        guard shownTitle?.symbol != symbol || shownTitle?.title != title else { return }
        shownTitle = (symbol, title)
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        button.title = title
        button.setAccessibilityLabel("Better Stage，当前工作区 \(ws.label)")
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let state = coordinator.state
        let shortcuts = Dictionary(coordinator.config.hotkeys.map { ($0.command, $0.combo) }, uniquingKeysWith: { a, _ in a })

        for display in state.displays {
            if state.displays.count > 1 { menu.addItem(.sectionHeader(title: display.name)) }
            for ws in state.workspaces(on: display.id).sorted(by: { $0.index < $1.index }) {
                let count = ws.windowOrder.count
                let title = "\(ws.index)  \(ws.name ?? "工作区")" + (count > 0 ? "  ·  \(count)" : "")
                let entry = action(title) { [weak coordinator] in coordinator?.select(ws.id) }
                entry.state = state.activeWorkspace[display.id] == ws.id ? .on : .off
                if let combo = shortcuts[.switchTo(ws.id)] { entry.toolTip = combo.description }
                menu.addItem(entry)
            }
        }

        menu.addItem(.separator())
        if let ws = state.operationDisplay.flatMap({ state.activeWorkspace[$0] }).flatMap(state.workspace) {
            let layout = NSMenuItem(title: "当前工作区布局", action: nil, keyEquivalent: "")
            let layouts = NSMenu()
            for (mode, title) in [(LayoutMode.bsp, "BSP 平铺"), (.scroll, "滚动列"), (.float, "浮动")] {
                let choice = action(title) { [weak coordinator] in coordinator?.perform(.setLayout(mode)) }
                choice.state = ws.layout == mode ? .on : .off
                if let combo = shortcuts[.setLayout(mode)] { choice.toolTip = combo.description }
                layouts.addItem(choice)
            }
            layout.submenu = layouts
            menu.addItem(layout)
        }
        let live = action("实时预览") { [weak coordinator] in
            guard let coordinator else { return }
            coordinator.setLivePreview(!coordinator.state.strip.livePreview)
        }
        live.state = state.strip.livePreview ? .on : .off
        live.toolTip = "关闭后，其他工作区只显示最后一张画面"
        live.isEnabled = coordinator.demo == nil
        menu.addItem(live)
        let dim = action("淡化其他应用窗口") { [weak coordinator] in
            guard let coordinator else { return }
            coordinator.setDimInactiveWindows(!coordinator.config.dim.enabled)
        }
        dim.state = coordinator.config.dim.enabled ? .on : .off
        dim.toolTip = "聚焦窗口所属的应用保持明亮，其他应用的窗口变暗"
        menu.addItem(dim)
        let theme = NSMenuItem(title: "主题", action: nil, keyEquivalent: "")
        let themes = NSMenu()
        for (value, title) in [(Theme.system, "跟随系统"), (.dark, "深色"), (.light, "浅色")] {
            let choice = action(title) { [weak coordinator] in coordinator?.setTheme(value) }
            choice.state = coordinator.config.theme == value ? .on : .off
            themes.addItem(choice)
        }
        theme.submenu = themes
        menu.addItem(theme)
        let login = action(LoginItem.isAvailable ? "开机启动" : "开机启动（需从应用包运行）") { [weak coordinator] in
            coordinator?.toggleLaunchAtLogin()
        }
        login.state = LoginItem.isEnabled ? .on : LoginItem.needsApproval ? .mixed : .off
        if LoginItem.needsApproval { login.toolTip = "等待在“系统设置 › 通用 › 登录项”中允许" }
        menu.addItem(login)
        let move = NSMenuItem(title: "将当前窗口移到", action: nil, keyEquivalent: "")
        let moveMenu = NSMenu()
        for ws in state.workspaces.sorted(by: { $0.index < $1.index }) {
            moveMenu.addItem(action("\(ws.index)  \(ws.name ?? "工作区")") { [weak coordinator] in
                coordinator?.perform(.moveWindow(ws.id))
            })
        }
        move.submenu = moveMenu
        move.isEnabled = state.focusedWindow != nil
        menu.addItem(move)
        if state.displays.count > 1 {
            menu.addItem(action("将当前工作区移到下一显示器") { [weak coordinator] in
                coordinator?.perform(.moveWorkspaceToNextDisplay)
            })
        }
        // Quitting always puts parked windows back (see AppDelegate), so this is the explicit recovery path.
        menu.addItem(action("恢复所有窗口并退出") { NSApp.terminate(nil) })

        menu.addItem(.separator())
        if coordinator.demo == nil {
            if !Permissions.hasAccessibility {
                menu.addItem(action("授予辅助功能权限…") { Permissions.openAccessibilitySettings() })
            }
            if !Permissions.hasScreenRecording {
                menu.addItem(action("授予屏幕录制权限…") { Permissions.openScreenRecordingSettings() })
            }
        }
        menu.addItem(action("打开配置文件") { ConfigStore.reveal() })
        menu.addItem(action("重新加载配置") { [weak coordinator] in coordinator?.reloadConfig() })
        if !coordinator.warnings.isEmpty {
            let warnings = NSMenuItem(title: "配置提示（\(coordinator.warnings.count)）", action: nil, keyEquivalent: "")
            let sub = NSMenu()
            coordinator.warnings.forEach { sub.addItem(NSMenuItem(title: $0, action: nil, keyEquivalent: "")) }
            warnings.submenu = sub
            menu.addItem(warnings)
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "退出 Better Stage", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func action(_ title: String, _ handler: @escaping @MainActor () -> Void) -> NSMenuItem {
        let item = ClosureMenuItem(title: title, handler: handler)
        return item
    }
}

private final class ClosureMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    init(title: String, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError() }

    @objc private func run() {
        MainActor.assumeIsolated { handler() }
    }
}
