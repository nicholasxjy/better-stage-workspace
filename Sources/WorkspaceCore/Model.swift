import CoreGraphics

/// Stable identity of a configured workspace. Names and indexes are only labels, so renaming
/// never breaks hotkeys or app rules that reference the workspace.
public struct WorkspaceID: Hashable, Comparable, Sendable, CustomStringConvertible {
    public let rawValue: Int
    public init(_ rawValue: Int) { self.rawValue = rawValue }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { "ws#\(rawValue)" }
}

/// The CGWindowID of a managed window. Stable while the owning app keeps the window open.
public struct WindowID: Hashable, Comparable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: UInt32
    public init(_ rawValue: UInt32) { self.rawValue = rawValue }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var description: String { "win#\(rawValue)" }

    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(UInt32.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// How a workspace arranges its windows: binary space partitioning, columns on a strip that
/// scrolls sideways (like niri), or free placement.
public enum LayoutMode: String, Codable, Sendable, CaseIterable {
    case bsp
    case scroll
    case float

    /// BSP and scroll tile their windows; free layout does not.
    public var isTiling: Bool { self != .float }
}

public enum Direction: String, Sendable, CaseIterable {
    case left, down, up, right
}

public enum ResizeStep: String, Sendable {
    case grow, shrink
}

public enum DisplaySelector: Equatable, Sendable {
    case main
    case secondary
    /// 1-based position when displays are ordered left to right.
    case position(Int)
    /// Case-insensitive substring of the display's localized name.
    case name(String)

    init(_ text: String) {
        switch text.lowercased() {
        case "main", "primary": self = .main
        case "secondary": self = .secondary
        default: self = Int(text).map(Self.position) ?? .name(text)
        }
    }

    func resolve(in displays: [DisplayInfo]) -> DisplayID? {
        let ordered = displays.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
        switch self {
        case .main: return displays.first(where: \.isMain)?.id
        case .secondary: return displays.first(where: { !$0.isMain })?.id
        case .position(let n): return ordered.indices.contains(n - 1) ? ordered[n - 1].id : nil
        case .name(let text): return displays.first { $0.name.localizedCaseInsensitiveContains(text) }?.id
        }
    }
}

public struct Workspace: Equatable, Sendable, Identifiable {
    public let id: WorkspaceID
    /// 1-based default index shown when the workspace has no name.
    public let index: Int
    public var name: String?
    public var preferredDisplay: DisplaySelector?
    public internal(set) var display: DisplayID?
    /// Most recently focused first; also the stacking order used for previews.
    public internal(set) var windowOrder: [WindowID] = []
    public internal(set) var layout: LayoutMode = .bsp
    /// The tiling layout `toggle-layout` returns to from free layout.
    public internal(set) var tilingLayout: LayoutMode = .bsp
    /// Tiled windows of the workspace in BSP layout. Kept while in another layout so switching back restores it.
    public internal(set) var tree = BSPTree()
    /// Tiled windows of the workspace in scroll layout, kept like `tree`.
    public internal(set) var columns = ScrollColumns()

    public var label: String { name ?? String(index) }
}

public struct WindowDescriptor: Equatable, Sendable {
    public var id: WindowID
    public var pid: Int32
    public var bundleID: String?
    public var frame: CGRect
    public var title: String?
    /// Fixed-size windows cannot be tiled and always float.
    public var isResizable: Bool

    public init(id: WindowID, pid: Int32, bundleID: String?, frame: CGRect, title: String? = nil, isResizable: Bool = true) {
        self.id = id
        self.pid = pid
        self.bundleID = bundleID
        self.frame = frame
        self.title = title
        self.isResizable = isResizable
    }
}

public struct ManagedWindow: Equatable, Sendable {
    public let id: WindowID
    public let pid: Int32
    public let bundleID: String?
    public internal(set) var workspace: WorkspaceID
    /// Free-layout frame inside the workspace, independent of where the window is parked.
    /// Tiled windows are placed by their workspace's tree instead; see `WorkspaceState.placedFrame(of:)`.
    public internal(set) var frame: CGRect
    public internal(set) var isMinimized = false
    /// The owning app is hidden (⌘H).
    public internal(set) var isAppHidden = false
    /// In native full screen, on a Space of its own.
    public internal(set) var isFullscreen = false
    /// Floats above the tiled windows (float rule, fixed size or `toggle-float`).
    public internal(set) var isFloating = false
    /// False until `frame` is a position the user saw in free layout; leaving BSP then keeps the tiled position.
    public internal(set) var hasFloatFrame = false

    /// Minimized, hidden with its app or in native full screen: not shown in its workspace and
    /// out of its tree, so no empty cell stays behind.
    public var isSuspended: Bool { isMinimized || isAppHidden || isFullscreen }
}

public enum Command: Hashable, Sendable {
    case switchTo(WorkspaceID)
    case switchNext
    case switchPrevious
    case backAndForth
    case moveWindow(WorkspaceID)
    case moveWindowAndFollow(WorkspaceID)
    case moveWorkspaceToNextDisplay
    case focus(Direction)
    case swap(Direction)
    case resize(ResizeStep)
    case balance
    case rotate
    case toggleLayout
    case setLayout(LayoutMode)
    case toggleFloat
    /// Scroll layout: move the focused window into the neighbouring column, or out of its own.
    case consumeOrExpel(Direction)
    /// Scroll layout: next preset width of the focused column.
    case cycleColumnWidth
}

/// What the platform layer has to do after a state change, besides re-applying visibility.
public struct Transition: Equatable, Sendable {
    public var layoutChanged: Bool
    public var focusWindow: WindowID?
    public var focusDisplay: DisplayID?

    public init(layoutChanged: Bool = false, focusWindow: WindowID? = nil, focusDisplay: DisplayID? = nil) {
        self.layoutChanged = layoutChanged
        self.focusWindow = focusWindow
        self.focusDisplay = focusDisplay
    }

    public static let none = Transition()
}

extension Workspace {
    /// Whether the window is placed by the structure of the current layout.
    func tiles(_ id: WindowID) -> Bool {
        switch layout {
        case .bsp: tree.contains(id)
        case .scroll: columns.contains(id)
        case .float: false
        }
    }

    /// A workspace starting in free layout returns to the default tiling layout, else to BSP.
    mutating func setInitialLayout(_ mode: LayoutMode, default defaultMode: LayoutMode) {
        layout = mode
        tilingLayout = mode.isTiling ? mode : defaultMode.isTiling ? defaultMode : .bsp
    }
}
