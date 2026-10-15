import AppKit
import CoreText
import CoreVideo
import WorkspaceCore

/// `--demo`: synthetic windows with continuously changing content. Exercises the strip, its
/// animations and the frame pipeline without Accessibility or Screen Recording permission.
@MainActor
final class DemoContent: FrameSource {
    enum Style: CaseIterable { case editor, terminal, browser, notes, music, chat }

    private struct FakeWindow {
        let id: WindowID
        let pid: pid_t
        let style: Style
        let title: String
    }

    private static let apps: [Style: (pid: pid_t, bundle: String)] = [
        .editor: (9001, "com.apple.dt.Xcode"),
        .terminal: (9002, "com.apple.Terminal"),
        .browser: (9003, "com.apple.Safari"),
        .notes: (9004, "com.apple.Notes"),
        .music: (9005, "com.apple.Music"),
        .chat: (9006, "com.apple.MobileSMS"),
    ]

    /// Normalized frames per workspace position; later workspaces stay empty.
    private static let layouts: [[(Style, CGRect, String)]] = [
        [(.editor, CGRect(x: 0.03, y: 0.04, width: 0.64, height: 0.86), "WorkspaceState.swift"),
         (.terminal, CGRect(x: 0.52, y: 0.46, width: 0.45, height: 0.5), "zsh — swift test")],
        [(.browser, CGRect(x: 0.07, y: 0.05, width: 0.82, height: 0.88), "Apple Developer")],
        [(.notes, CGRect(x: 0.04, y: 0.12, width: 0.38, height: 0.72), "资料摘录"),
         (.browser, CGRect(x: 0.34, y: 0.05, width: 0.62, height: 0.82), "ScreenCaptureKit"),
         (.terminal, CGRect(x: 0.2, y: 0.3, width: 0.5, height: 0.5), "zsh — swift build")],
        [(.chat, CGRect(x: 0.18, y: 0.1, width: 0.56, height: 0.78), "信息")],
        [(.music, CGRect(x: 0.1, y: 0.14, width: 0.58, height: 0.62), "音乐"),
         (.terminal, CGRect(x: 0.6, y: 0.5, width: 0.36, height: 0.42), "htop")],
    ]

    private let hub: PreviewHub
    private var windows: [WindowID: FakeWindow] = [:]
    private var desired: [WindowID: CGSize] = [:]
    private var pools: [WindowID: (size: CGSize, pool: CVPixelBufferPool)] = [:]
    private var timer: Timer?
    private let start = Date()

    var framesPerSecond: Double = 8 {
        didSet { restartTimer() }
    }

    init(hub: PreviewHub) {
        self.hub = hub
    }

    /// Built-in configuration: "代码" tiles, "设计" uses free layout, "资料" stacks its windows.
    /// `--position top|left|right` previews the other sidebar positions.
    static func config() -> ConfigLoadResult {
        let args = CommandLine.arguments
        let position = args.firstIndex(of: "--position").flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil } ?? "left"
        let json = """
        {
          "workspaces": [ { "name": "代码" }, { "name": "设计", "layout": "float" }, { "name": "资料", "layout": "stack" }, { "name": "聊天" }, {}, {}, {} ],
          "gaps": { "outer": 12, "inner": 8 },
          "sidebar": { "position": "\(position)" }
        }
        """
        return (try? ConfigLoader.resolve(data: Data(json.utf8))) ?? ConfigLoader.resolve(ConfigFile())
    }

    func populate(_ state: inout WorkspaceState) {
        var next: UInt32 = 1
        for display in state.displays {
            guard let area = state.availableFrame(for: display.id) else { continue }
            let originalActive = state.activeWorkspace[display.id]
            for (position, ws) in state.workspaces(on: display.id).sorted(by: { $0.index < $1.index }).enumerated() {
                guard position < Self.layouts.count else { break }
                _ = state.switchTo(ws.id, now: .distantPast)
                for (style, rect, title) in Self.layouts[position] {
                    let id = WindowID(next)
                    next += 1
                    let app = Self.apps[style]!
                    windows[id] = FakeWindow(id: id, pid: app.pid, style: style, title: title)
                    let frame = CGRect(x: area.minX + rect.minX * area.width, y: area.minY + rect.minY * area.height,
                                       width: rect.width * area.width, height: rect.height * area.height)
                    _ = state.assignNewWindow(WindowDescriptor(id: id, pid: app.pid, bundleID: app.bundle, frame: frame),
                                              now: .distantPast)
                    _ = state.noteFocus(id, now: .distantPast)
                }
            }
            if let originalActive { _ = state.switchTo(originalActive, now: .distantPast) }
        }
    }

    func title(for id: WindowID) -> String? { windows[id]?.title }

    func appName(for pid: pid_t) -> String? {
        guard let bundle = Self.apps.values.first(where: { $0.pid == pid })?.bundle else { return nil }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
    }

    func icon(for pid: pid_t) -> NSImage? {
        guard let bundle = Self.apps.values.first(where: { $0.pid == pid })?.bundle,
              let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else {
            return NSImage(systemSymbolName: "macwindow", accessibilityDescription: nil)
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }

    func setDesired(live: [WindowID: CGSize], still: [WindowID: CGSize]) {
        desired = live.filter { windows[$0.key] != nil }
        let time = Date().timeIntervalSince(start)
        for (id, size) in still where windows[id] != nil { render(id, size: size, time: time) }
        for id in pools.keys where desired[id] == nil { pools[id] = nil }
        if timer == nil { restartTimer() }
        tick()
    }

    func stopAll() {
        timer?.invalidate()
        timer = nil
    }

    private func restartTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1 / framesPerSecond, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = 0.2 / framesPerSecond
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        let time = Date().timeIntervalSince(start)
        for (id, size) in desired { render(id, size: size, time: time) }
    }

    private func render(_ id: WindowID, size: CGSize, time: TimeInterval) {
        guard let window = windows[id], let buffer = makeBuffer(for: id, size: size) else { return }
        DemoRenderer.render(window.style, title: window.title, time: time + Double(id.rawValue) * 1.7, into: buffer)
        hub.publish(buffer, for: id)
    }

    private func makeBuffer(for id: WindowID, size: CGSize) -> CVPixelBuffer? {
        let pixelSize = CGSize(width: Int(size.width) & ~1, height: Int(size.height) & ~1)
        if pools[id]?.size != pixelSize {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: pixelSize.width,
                kCVPixelBufferHeightKey: pixelSize.height,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            guard let pool else { return nil }
            pools[id] = (pixelSize, pool)
        }
        var buffer: CVPixelBuffer?
        guard let pool = pools[id]?.pool else { return nil }
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}

/// Draws fake app content. Everything moves a little each frame so liveness is obvious.
enum DemoRenderer {
    static func render(_ style: DemoContent.Style, title: String, time: Double, into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: w, height: h, bitsPerComponent: 8,
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return }
        // Top-left origin to match window coordinates.
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1, y: -1)
        let W = CGFloat(w), H = CGFloat(h)
        let bar = max(H * 0.07, 10)
        let dark = style == .editor || style == .terminal || style == .music

        fill(ctx, CGRect(x: 0, y: 0, width: W, height: H), dark ? rgb(0.12, 0.12, 0.14) : rgb(0.98, 0.98, 0.97))
        let body = CGRect(x: 0, y: bar, width: W, height: H - bar)

        switch style {
        case .editor:
            fill(ctx, CGRect(x: 0, y: bar, width: W * 0.2, height: H - bar), rgb(0.16, 0.16, 0.19))
            let lineH = max(H * 0.035, 3)
            let scroll = (time * 10).truncatingRemainder(dividingBy: Double(lineH) * 4)
            var y = bar + lineH - CGFloat(scroll)
            var n = 0
            let palette = [rgb(0.99, 0.42, 0.6), rgb(0.42, 0.77, 0.99), rgb(0.62, 0.9, 0.45), rgb(0.99, 0.75, 0.35), rgb(0.75, 0.6, 0.99)]
            while y < H {
                let indent = CGFloat([0, 1, 2, 2, 1, 3, 2][n % 7]) * W * 0.03
                var x = W * 0.24 + indent
                for k in 0..<(2 + n % 3) {
                    let len = W * CGFloat([0.08, 0.14, 0.06, 0.2, 0.1][(n + k) % 5])
                    fill(ctx, CGRect(x: x, y: y, width: len, height: lineH * 0.55), palette[(n * 3 + k) % palette.count].copy(alpha: 0.85)!)
                    x += len + W * 0.015
                }
                y += lineH * 1.6
                n += 1
            }
            if Int(time * 2) % 2 == 0 { fill(ctx, CGRect(x: W * 0.62, y: H * 0.52, width: 2, height: lineH), .white) }
        case .terminal:
            let lineH = max(H * 0.06, 4)
            let count = Int(time * 3) % 12 + 1
            for i in 0..<count {
                let y = bar + lineH * 0.6 + CGFloat(i) * lineH * 1.3
                guard y < H - lineH else { break }
                let len = W * CGFloat(0.25 + Double((i * 37) % 50) / 100)
                fill(ctx, CGRect(x: W * 0.04, y: y, width: len, height: lineH * 0.6),
                     i % 3 == 0 ? rgb(0.38, 0.92, 0.55) : rgb(0.82, 0.84, 0.86, 0.8))
            }
            text(ctx, clock(time), at: CGPoint(x: W * 0.04, y: H - lineH * 1.6), size: lineH * 1.1, color: rgb(0.38, 0.92, 0.55))
        case .browser:
            fill(ctx, CGRect(x: 0, y: bar, width: W, height: H * 0.08), rgb(0.93, 0.94, 0.96))
            let hue = CGFloat((time * 0.05).truncatingRemainder(dividingBy: 1))
            let hero = CGRect(x: W * 0.08, y: bar + H * 0.14, width: W * 0.84, height: H * 0.34)
            gradient(ctx, hero, NSColor(hue: hue, saturation: 0.55, brightness: 0.95, alpha: 1).cgColor,
                     NSColor(hue: (hue + 0.15).truncatingRemainder(dividingBy: 1), saturation: 0.7, brightness: 0.85, alpha: 1).cgColor)
            text(ctx, title, at: CGPoint(x: hero.minX + W * 0.04, y: hero.midY - H * 0.03), size: H * 0.06, color: .white)
            for i in 0..<5 {
                let y = hero.maxY + H * 0.05 + CGFloat(i) * H * 0.06
                fill(ctx, CGRect(x: W * 0.08, y: y, width: W * CGFloat([0.8, 0.7, 0.84, 0.6, 0.76][i]), height: H * 0.022), rgb(0.78, 0.8, 0.84))
            }
            let progress = CGFloat((time * 0.15).truncatingRemainder(dividingBy: 1))
            fill(ctx, CGRect(x: 0, y: bar + H * 0.08 - 2, width: W * progress, height: 2), rgb(0.2, 0.48, 1))
        case .notes:
            fill(ctx, body, rgb(0.99, 0.96, 0.85))
            for i in 0..<12 {
                let y = bar + H * 0.06 + CGFloat(i) * H * 0.065
                guard y < H - H * 0.04 else { break }
                let reveal = min(1, max(0, CGFloat(time * 0.5) - CGFloat(i) * 0.15).truncatingRemainder(dividingBy: 2.5))
                fill(ctx, CGRect(x: W * 0.08, y: y, width: W * 0.8 * min(reveal, 1), height: H * 0.025), rgb(0.42, 0.36, 0.25, 0.75))
            }
        case .music:
            let hue = CGFloat((time * 0.08).truncatingRemainder(dividingBy: 1))
            let art = CGRect(x: W * 0.08, y: bar + H * 0.1, width: min(W * 0.4, H * 0.6), height: min(W * 0.4, H * 0.6))
            gradient(ctx, art, NSColor(hue: hue, saturation: 0.8, brightness: 0.9, alpha: 1).cgColor,
                     NSColor(hue: (hue + 0.4).truncatingRemainder(dividingBy: 1), saturation: 0.8, brightness: 0.6, alpha: 1).cgColor)
            let bars = 16
            for i in 0..<bars {
                let level = 0.25 + 0.75 * abs(sin(time * 3 + Double(i) * 0.7))
                let bw = W * 0.38 / CGFloat(bars)
                let bh = H * 0.4 * CGFloat(level)
                fill(ctx, CGRect(x: W * 0.55 + CGFloat(i) * bw, y: art.maxY - bh, width: bw * 0.7, height: bh), rgb(1, 0.3, 0.45, 0.9))
            }
            fill(ctx, CGRect(x: W * 0.08, y: H * 0.88, width: W * 0.84, height: 3), rgb(1, 1, 1, 0.2))
            fill(ctx, CGRect(x: W * 0.08, y: H * 0.88, width: W * 0.84 * CGFloat((time * 0.03).truncatingRemainder(dividingBy: 1)), height: 3), .white)
        case .chat:
            fill(ctx, CGRect(x: 0, y: bar, width: W * 0.3, height: H - bar), rgb(0.95, 0.95, 0.96))
            let shift = CGFloat((time * 12).truncatingRemainder(dividingBy: Double(H * 0.14)))
            for i in 0..<9 {
                let mine = i % 3 == 1
                let y = H - CGFloat(i) * H * 0.14 - H * 0.12 - shift
                guard y > bar else { continue }
                let bw = W * CGFloat([0.3, 0.42, 0.24, 0.36][i % 4])
                let rect = CGRect(x: mine ? W * 0.95 - bw : W * 0.34, y: y, width: bw, height: H * 0.09)
                ctx.addPath(CGPath(roundedRect: rect, cornerWidth: H * 0.04, cornerHeight: H * 0.04, transform: nil))
                ctx.setFillColor(mine ? rgb(0.18, 0.5, 1) : rgb(0.9, 0.9, 0.92))
                ctx.fillPath()
            }
        }

        // Title bar with traffic lights and a running clock.
        fill(ctx, CGRect(x: 0, y: 0, width: W, height: bar), dark ? rgb(0.2, 0.2, 0.23) : rgb(0.92, 0.92, 0.93))
        let dot = bar * 0.36
        for (i, color) in [rgb(1, 0.37, 0.34), rgb(1, 0.74, 0.18), rgb(0.16, 0.79, 0.25)].enumerated() {
            ctx.setFillColor(color)
            ctx.fillEllipse(in: CGRect(x: bar * 0.5 + CGFloat(i) * dot * 1.7, y: (bar - dot) / 2, width: dot, height: dot))
        }
        text(ctx, clock(time), at: CGPoint(x: W - bar * 4.2, y: bar * 0.22), size: bar * 0.5,
             color: dark ? rgb(1, 1, 1, 0.6) : rgb(0, 0, 0, 0.5))
    }

    private static func clock(_ time: Double) -> String {
        let now = Date()
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: now)
        return String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    private static func rgb(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private static func fill(_ ctx: CGContext, _ rect: CGRect, _ color: CGColor) {
        ctx.setFillColor(color)
        ctx.fill(rect)
    }

    private static func gradient(_ ctx: CGContext, _ rect: CGRect, _ a: CGColor, _ b: CGColor) {
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [a, b] as CFArray, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: rect.height * 0.08, cornerHeight: rect.height * 0.08, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(g, start: CGPoint(x: rect.minX, y: rect.minY), end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        ctx.restoreGState()
    }

    private static func text(_ ctx: CGContext, _ string: String, at point: CGPoint, size: CGFloat, color: CGColor) {
        guard size >= 3 else { return }
        let font = CTFontCreateWithName("SFMono-Medium" as CFString, size, nil)
        let attributed = NSAttributedString(string: string, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
        ])
        let line = CTLineCreateWithAttributedString(attributed)
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        ctx.textPosition = CGPoint(x: point.x, y: point.y + size)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }
}
