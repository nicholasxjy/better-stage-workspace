import Foundation
import WorkspaceCore

/// Remembers logical frames, membership and layouts of managed windows so parked windows can be
/// brought back after a crash, and so a restart keeps windows in their workspaces, BSP cells and columns
/// while the owning apps keep running (window IDs do not survive an app relaunch).
struct RecoveryStore {
    struct Entry: Codable {
        let windowID: UInt32
        let pid: Int32
        let workspaceIndex: Int
        let x, y, width, height: Double
        var floating: Bool?
        var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }

    struct LayoutEntry: Codable {
        let workspaceIndex: Int
        let layout: LayoutMode
        let tree: BSPTree
        /// Absent in files written before the scroll layout.
        var columns: ScrollColumns?
        var tilingLayout: LayoutMode?
    }

    struct Snapshot: Codable {
        var windows: [Entry] = []
        var layouts: [LayoutEntry] = []

        func entry(for id: WindowID) -> Entry? { windows.first { $0.windowID == id.rawValue } }
    }

    let url: URL

    static let standard: RecoveryStore = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BetterStage", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return RecoveryStore(url: base.appendingPathComponent("recovery.json"))
    }()

    /// Also reads the window list written by versions before layouts were saved.
    func load() -> Snapshot {
        guard let data = try? Data(contentsOf: url) else { return Snapshot() }
        if let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) { return snapshot }
        if let entries = try? JSONDecoder().decode([Entry].self, from: data) { return Snapshot(windows: entries) }
        return Snapshot()
    }

    /// Writes run in order on one background queue, so disk latency never stalls the UI.
    private static let queue = DispatchQueue(label: "dev.betterstage.recovery", qos: .utility)
    /// Bytes last written per file, touched only on `queue`; unchanged snapshots are not rewritten.
    nonisolated(unsafe) private static var written: [URL: Data] = [:]

    /// Saves in the background; used while running.
    func saveLater(_ state: WorkspaceState) {
        guard let data = encode(state) else { return }
        let url = url
        Self.queue.async { Self.write(data, to: url) }
    }

    /// Saves before returning, after any pending background save; used while quitting.
    func save(_ state: WorkspaceState) {
        guard let data = encode(state) else { return }
        let url = url
        Self.queue.sync { Self.write(data, to: url) }
    }

    private func encode(_ state: WorkspaceState) -> Data? {
        var snapshot = Snapshot()
        snapshot.windows = state.windows.values.compactMap { window -> Entry? in
            guard let ws = state.workspace(window.workspace) else { return nil }
            return Entry(windowID: window.id.rawValue, pid: window.pid, workspaceIndex: ws.index,
                         x: window.frame.minX, y: window.frame.minY,
                         width: window.frame.width, height: window.frame.height,
                         floating: window.isFloating)
        }
        // Stable order, so an unchanged state encodes to the same bytes.
        snapshot.windows.sort { $0.windowID < $1.windowID }
        snapshot.layouts = state.workspaces.map {
            LayoutEntry(workspaceIndex: $0.index, layout: $0.layout, tree: $0.tree, columns: $0.columns,
                        tilingLayout: $0.tilingLayout)
        }
        return try? JSONEncoder().encode(snapshot)
    }

    private static func write(_ data: Data, to url: URL) {
        guard written[url] != data else { return }
        do {
            try data.write(to: url, options: .atomic)
            written[url] = data
        } catch {}
    }

    func clear() {
        let url = url
        Self.queue.sync {
            Self.written[url] = nil
            try? FileManager.default.removeItem(at: url)
        }
    }
}
