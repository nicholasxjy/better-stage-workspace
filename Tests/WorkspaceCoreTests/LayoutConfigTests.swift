import CoreGraphics
import Foundation
import Testing
@testable import WorkspaceCore

private func resolve(_ json: String) throws -> ConfigLoadResult {
    try ConfigLoader.resolve(data: Data(json.utf8))
}

private func bindings(_ result: ConfigLoadResult) -> [KeyCombo: Command] {
    Dictionary(uniqueKeysWithValues: result.config.hotkeys.map { ($0.combo, $0.command) })
}

@Suite("Layout configuration")
struct LayoutConfigTests {
    @Test func layoutGapsAndSidebarAreRead() throws {
        let result = try resolve("""
        {
          "layout": { "default": "float" },
          "workspaces": [ { "name": "代码", "layout": "bsp" }, { "name": "设计" } ],
          "gaps": { "outer": 20, "inner": 4 },
          "sidebar": { "position": "right", "size": 240, "showWallpaper": false }
        }
        """)
        #expect(result.warnings.isEmpty)
        #expect(result.config.layout == LayoutSettings(defaultMode: .float, innerGap: 4))
        #expect(result.config.workspaces.map(\.layout) == [.bsp, nil])
        #expect(result.config.strip == StripSettings(position: .right, thickness: 240, gap: 20, showsWallpaper: false))
    }

    @Test func gapsAreClampedAndUnknownLayoutsWarn() throws {
        let result = try resolve("""
        { "layout": { "default": "grid" }, "workspaces": [ { "layout": "stack" } ], "gaps": { "outer": -5, "inner": 500 } }
        """)
        #expect(result.config.layout == LayoutSettings(defaultMode: .bsp, innerGap: 64))
        #expect(result.config.strip.gap == 0)
        #expect(result.config.workspaces[0].layout == nil)
        #expect(result.warnings.count == 2)
    }

    @Test func legacyStripStillWorksWithARenameHint() throws {
        let legacy = try resolve(#"{ "strip": { "position": "top" } }"#)
        #expect(legacy.config.strip.position == .top)
        #expect(legacy.warnings.count == 1)

        let both = try resolve(#"{ "strip": { "position": "top" }, "sidebar": { "position": "right" } }"#)
        #expect(both.config.strip.position == .right)
        #expect(both.warnings.count == 1)
    }

    @Test func appRulesCanFollowAndFloatRulesAreRead() throws {
        let result = try resolve("""
        {
          "workspaces": [ { "name": "代码" }, { "name": "资料" } ],
          "appRules": [
            { "bundleId": "com.apple.dt.Xcode", "workspace": "代码", "follow": true },
            { "bundleId": "com.apple.Safari", "workspace": "资料" }
          ],
          "floatRules": [ { "bundleId": "com.apple.systempreferences" }, { "bundleId": "com.tinyspeck.slackmacgap", "title": "Huddle" } ]
        }
        """)
        let ids = result.config.workspaces.map(\.id)
        #expect(result.config.appRules["com.apple.dt.Xcode"] == AppRoute(workspace: ids[0], follow: true))
        #expect(result.config.appRules["com.apple.Safari"] == AppRoute(workspace: ids[1], follow: false))
        #expect(result.config.floatRules == [
            FloatRule(bundleID: "com.apple.systempreferences", titleContains: nil),
            FloatRule(bundleID: "com.tinyspeck.slackmacgap", titleContains: "Huddle"),
        ])
    }

    @Test func defaultHotkeysIncludeTheTilingCommands() throws {
        let map = bindings(try resolve("{}"))
        let ctrlAlt: Set<KeyModifier> = [.control, .option]
        #expect(map[KeyCombo(key: "left", modifiers: ctrlAlt)] == .focus(.left))
        #expect(map[KeyCombo(key: "down", modifiers: ctrlAlt.union([.shift]))] == .swap(.down))
        #expect(map[KeyCombo(key: "=", modifiers: ctrlAlt)] == .resize(.grow))
        #expect(map[KeyCombo(key: "-", modifiers: ctrlAlt)] == .resize(.shrink))
        #expect(map[KeyCombo(key: "0", modifiers: ctrlAlt)] == .balance)
        #expect(map[KeyCombo(key: "r", modifiers: ctrlAlt)] == .rotate)
        // Vim-style focus next to the arrows; ⌃⌥T is taken by common launchers, so the layout
        // toggle sits on ⌃⌥Space.
        for (key, direction) in [("h", Direction.left), ("j", .down), ("k", .up), ("l", .right)] {
            #expect(map[KeyCombo(key: key, modifiers: ctrlAlt)] == .focus(direction))
        }
        #expect(map[KeyCombo(key: "space", modifiers: ctrlAlt)] == .toggleLayout)
        #expect(map[KeyCombo(key: "t", modifiers: ctrlAlt)] == nil)
        #expect(map[KeyCombo(key: "f", modifiers: ctrlAlt)] == .toggleFloat)
        #expect(map[KeyCombo(key: "right", modifiers: ctrlAlt.union([.command]))] == .moveWorkspaceToNextDisplay)
    }

    @Test func configuredHotkeysMergeOverTheDefaults() throws {
        let result = try resolve("""
        {
          "workspaces": [ { "name": "代码" }, { "name": "资料" } ],
          "hotkeys": {
            "ctrl+alt+r": "none",
            "alt+1": "move-window-follow 资料",
            "ctrl+alt+shift+t": "toggle-layout"
          }
        }
        """)
        #expect(result.warnings.isEmpty)
        let map = bindings(result)
        let ids = result.config.workspaces.map(\.id)
        #expect(map[KeyCombo(key: "r", modifiers: [.control, .option])] == nil)
        #expect(map[KeyCombo(key: "1", modifiers: [.option])] == .moveWindowAndFollow(ids[1]))
        #expect(map[KeyCombo(key: "t", modifiers: [.control, .option, .shift])] == .toggleLayout)
        // Untouched defaults stay.
        #expect(map[KeyCombo(key: "2", modifiers: [.option])] == .switchTo(ids[1]))
        #expect(map[KeyCombo(key: "f", modifiers: [.control, .option])] == .toggleFloat)
    }

    @Test func configuringACommandReleasesItsDefaultCombos() throws {
        let result = try resolve("""
        {
          "workspaces": [ { "name": "代码" }, { "name": "资料" } ],
          "hotkeys": {
            "ctrl+alt+shift+t": "toggle-layout",
            "cmd+alt+h": "focus left",
            "ctrl+1": "workspace 代码",
            "ctrl+alt+r": "none",
            "cmd+alt+x": "explode"
          }
        }
        """)
        let map = bindings(result)
        let ids = result.config.workspaces.map(\.id)
        let ctrlAlt: Set<KeyModifier> = [.control, .option]
        #expect(map[KeyCombo(key: "t", modifiers: ctrlAlt.union([.shift]))] == .toggleLayout)
        #expect(map[KeyCombo(key: "space", modifiers: ctrlAlt)] == nil)
        // Every default combo of the command is released, both the arrow and the vim key.
        #expect(map[KeyCombo(key: "h", modifiers: [.command, .option])] == .focus(.left))
        #expect(map[KeyCombo(key: "left", modifiers: ctrlAlt)] == nil)
        #expect(map[KeyCombo(key: "h", modifiers: ctrlAlt)] == nil)
        // Commands match after resolving workspace names, so ⌥1 is released by "workspace 代码".
        #expect(map[KeyCombo(key: "1", modifiers: [.control])] == .switchTo(ids[0]))
        #expect(map[KeyCombo(key: "1", modifiers: [.option])] == nil)
        // Other defaults stay, and "none" or an invalid command releases no command.
        #expect(map[KeyCombo(key: "2", modifiers: [.option])] == .switchTo(ids[1]))
        #expect(map[KeyCombo(key: "right", modifiers: ctrlAlt)] == .focus(.right))
        #expect(map[KeyCombo(key: "r", modifiers: ctrlAlt)] == nil)
        #expect(result.config.hotkeys.filter { $0.command == .rotate }.isEmpty)
        #expect(map[KeyCombo(key: "f", modifiers: ctrlAlt)] == .toggleFloat)
        #expect(result.warnings.count == 1)
    }

    @Test(arguments: [
        ("focus up", Command.focus(.up)), ("swap left", .swap(.left)), ("resize grow", .resize(.grow)),
        ("resize shrink", .resize(.shrink)), ("balance", .balance), ("rotate", .rotate),
        ("toggle-layout", .toggleLayout), ("toggle-float", .toggleFloat), ("layout scroll", .setLayout(.scroll)),
        ("consume-or-expel right", .consumeOrExpel(.right)), ("cycle-column-width", .cycleColumnWidth),
    ])
    func tilingCommandsParse(text: String, expected: Command) throws {
        let result = try resolve(#"{ "hotkeys": { "cmd+alt+k": "\#(text)" } }"#)
        #expect(result.warnings.isEmpty)
        #expect(bindings(result)[KeyCombo(key: "k", modifiers: [.command, .option])] == expected)
    }

    @Test func badTilingArgumentsWarn() throws {
        let result = try resolve("""
        { "hotkeys": { "cmd+alt+k": "focus sideways", "cmd+alt+j": "resize huge", "cmd+alt+l": "layout grid",
                       "cmd+alt+h": "consume-or-expel up" } }
        """)
        #expect(result.warnings.count == 4)
    }

    @Test func scrollIsALayout() throws {
        let result = try resolve(#"{ "layout": { "default": "scroll" }, "workspaces": [ { "layout": "float" } ] }"#)
        #expect(result.warnings.isEmpty)
        #expect(result.config.layout.defaultMode == .scroll)
        let state = WorkspaceState(config: result.config, displays: [Fixtures.laptop])
        // toggle-layout leaves free layout for the default tiling layout.
        #expect(state.workspaces[0].tilingLayout == .scroll)
    }

    @Test func scrollCommandsHaveDefaultKeys() throws {
        let map = bindings(try resolve("{}"))
        let ctrlAlt: Set<KeyModifier> = [.control, .option]
        #expect(map[KeyCombo(key: "[", modifiers: ctrlAlt)] == .consumeOrExpel(.left))
        #expect(map[KeyCombo(key: "]", modifiers: ctrlAlt)] == .consumeOrExpel(.right))
        #expect(map[KeyCombo(key: "w", modifiers: ctrlAlt)] == .cycleColumnWidth)
    }
}

@Suite("Theme configuration")
struct ThemeConfigTests {
    @Test func themeDefaultsToSystemAndIsRead() throws {
        #expect(try resolve("{}").config.theme == .system)
        #expect(try resolve(#"{ "theme": "dark" }"#).config.theme == .dark)
        #expect(try resolve(#"{ "theme": "Light" }"#).config.theme == .light)
    }

    @Test func unknownThemesWarnAndFollowTheSystem() throws {
        let result = try resolve(#"{ "theme": "sepia" }"#)
        #expect(result.config.theme == .system)
        #expect(result.warnings.count == 1)
    }
}
