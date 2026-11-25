import SwiftUI
import AppKit

private final class PreviewModel: ObservableObject {
    @Published var paths: [String] = []
    @Published var index = 0
}

/// A floating glass panel with one screenshot at full size. It does not take focus from the app you are in until you click it.
/// Left/right step through the turn's screenshots; Esc, or a click anywhere outside, closes it.
private final class PreviewPanel: NSPanel {
    var onKey: ((UInt16) -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func keyDown(with event: NSEvent) {
        if [53, 123, 124].contains(event.keyCode) { onKey?(event.keyCode) } else { super.keyDown(with: event) }
    }
    override func cancelOperation(_ sender: Any?) { onKey?(53) }
}

@MainActor
final class ScreenshotPreview {
    static let shared = ScreenshotPreview()
    private var panel: PreviewPanel?
    private let model = PreviewModel()
    private var globalMonitor: Any?
    private var localMonitor: Any?

    /// dev demos: clicks elsewhere (the person using the Mac) must not close the preview mid-capture
    var ignoreOutsideClicks = false
    var isOpen: Bool { panel?.isVisible ?? false }
    var frame: NSRect? { panel?.frame }
    var debug: String { guard let p = panel else { return "no panel" }; return "vis=\(p.isVisible) alpha=\(p.alphaValue) level=\(p.level.rawValue) win=\(p.windowNumber) occl=\(p.occlusionState.rawValue) content=\(p.contentView?.frame ?? .zero) screen=\(String(describing: p.screen?.frame))" }

    func show(paths: [String], index: Int) {
        guard !paths.isEmpty else { return }
        model.paths = paths
        model.index = min(max(0, index), paths.count - 1)
        if panel == nil { makePanel() }
        layout()
        panel?.orderFrontRegardless()      // shown without activating Tandem or taking key focus
        installMonitors()
    }

    func close() {
        panel?.orderOut(nil)
        if let g = globalMonitor { NSEvent.removeMonitor(g); globalMonitor = nil }
        if let l = localMonitor { NSEvent.removeMonitor(l); localMonitor = nil }
    }

    func step(_ d: Int) {
        let n = model.paths.count
        guard n > 1 else { return }
        model.index = (model.index + d + n) % n
        layout()
    }

    private func makePanel() {
        let p = PreviewPanel(contentRect: NSRect(x: 0, y: 0, width: 800, height: 560), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)   // floating, and above the pill itself
        p.hidesOnDeactivate = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.onKey = { [weak self] code in
            guard let self else { return }
            if code == 53 { self.close() } else { self.step(code == 123 ? -1 : 1) }
        }
        let host = NSHostingView(rootView: PreviewContent(model: model, step: { [weak self] d in self?.step(d) }, close: { [weak self] in self?.close() }))
        host.sizingOptions = []
        p.contentView = host
        panel = p
    }

    /// Sized to the image, centred on the screen, below the pill.
    private func layout() {
        guard let p = panel, model.index < model.paths.count else { return }
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let vis = screen.visibleFrame
        var aspect: CGFloat = 1.6
        if let img = ThumbCache.image(model.paths[model.index], maxPixel: 64), img.size.height > 0 { aspect = img.size.width / img.size.height }
        let chrome: CGFloat = 56, pad: CGFloat = 12
        let maxW = min(vis.width * 0.72, 1180), maxH = vis.height * 0.70 - chrome
        var w = maxW, h = w / aspect
        if h > maxH { h = maxH; w = h * aspect }
        w = max(w, 320)
        let size = NSSize(width: w + pad * 2, height: h + chrome + pad)
        p.setFrame(NSRect(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2 - vis.height * 0.04, width: size.width, height: size.height), display: true)
    }

    private func installMonitors() {
        guard globalMonitor == nil else { return }
        // a click in any other app closes it
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in if self?.ignoreOutsideClicks == false { self?.close() } }
        }
        // a click in one of our own windows closes it too, unless it is on the preview or on a thumbnail in the pill
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            guard let self, e.window !== self.panel else { return e }
            if !(e.window is KeyablePanel) { self.close() }
            return e
        }
    }
}

private struct PreviewContent: View {
    @ObservedObject var model: PreviewModel
    let step: (Int) -> Void
    let close: () -> Void
    @State private var image: NSImage?

    private var path: String { model.index < model.paths.count ? model.paths[model.index] : "" }

    var body: some View {
        VStack(spacing: 8) {
            ZStack {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.lineStrong, lineWidth: 1))
                } else {
                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Theme.fill3)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: 14) {
                Text(ShotInfo.caption(path: path, index: model.index)).font(Theme.ui(12)).foregroundStyle(Theme.fg2)
                Spacer()
                if model.paths.count > 1 {
                    Button("Previous") { step(-1) }.buttonStyle(.plain).font(Theme.ui(12)).foregroundStyle(Theme.fg3)
                    Text("\(model.index + 1) of \(model.paths.count)").font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.fg4)
                    Button("Next") { step(1) }.buttonStyle(.plain).font(Theme.ui(12)).foregroundStyle(Theme.fg3)
                }
                Button("Close") { close() }.buttonStyle(.plain).font(Theme.ui(12)).foregroundStyle(Theme.fg3)
            }
            .frame(height: 30)
            .padding(.horizontal, 6)
        }
        .padding(12)
        .tandemGlass(cornerRadius: 24)
        .environment(\.colorScheme, .dark)
        .task(id: path) {
            let p = path
            image = await Task.detached(priority: .userInitiated) { ThumbCache.image(p, maxPixel: 2400) }.value
        }
    }
}
