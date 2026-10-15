import AppKit
import ImageIO
import SwiftUI
import WorkspaceCore

/// Borderless, non-activating panel: clicking the strip never steals keyboard focus from the
/// user's window, and the strip stays on every Space but not inside native full screen.
final class StripPanel: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenNone]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class StripController {
    let model: StripModel
    private let panel = StripPanel()
    private var shown = false

    init(model: StripModel) {
        self.model = model
        let host = FirstMouseHostingView(rootView: StripView(model: model))
        host.sizingOptions = []
        panel.contentView = host
    }

    /// `frame` is in AX coordinates.
    func place(_ frame: CGRect) {
        let target = ScreenSpace.toCocoa(frame)
        if panel.frame != target { panel.setFrame(target, display: true) }
        guard !shown else { return }
        shown = true
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.25, 1)
            panel.animator().alphaValue = 1
        }
    }

    func close() {
        panel.orderOut(nil)
    }
}

/// Downsampled, cached desktop pictures used as the backdrop of previews.
@MainActor
enum WallpaperCache {
    private static var images: [URL: CGImage] = [:]
    private static var loading: Set<URL> = []

    static func image(for display: DisplayID, completion: @escaping (CGImage?) -> Void) {
        guard let screen = NSScreen.screen(for: display), let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            completion(nil)
            return
        }
        if let image = images[url] { return completion(image) }
        guard !loading.contains(url) else { return }
        loading.insert(url)
        DispatchQueue.global(qos: .utility).async {
            let image = downsample(url)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    loading.remove(url)
                    images[url] = image
                    completion(image)
                }
            }
        }
    }

    private nonisolated static func downsample(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 720,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
