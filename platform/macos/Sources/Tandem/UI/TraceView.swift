import SwiftUI
import AppKit
import ImageIO

/// An assistant reply with a quiet "Details" control under it that opens thinking, steps and screenshots in place.
struct AssistantBlock: View {
    let msg: ChatMessage
    @ObservedObject var state: AppState

    private var open: Bool { state.expandedDetails.contains(msg.id) }
    private var hasDetails: Bool { !(msg.trace?.isEmpty ?? true) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            let cut = InterruptSplit.split(text: msg.text, unheard: msg.interrupted)
            HStack(spacing: 0) {
                RichText(text: cut?.heard ?? msg.text)
                Spacer(minLength: 24)
            }
            if let u = msg.interrupted, !u.isEmpty { NotHeardNote(unheard: cut?.unheard ?? u).padding(.top, 2) }
            if hasDetails, let trace = msg.trace {
                Button(open ? "Hide details" : "Details") {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                        if open { state.expandedDetails.remove(msg.id) } else { state.expandedDetails.insert(msg.id) }
                    }
                }
                .buttonStyle(.plain)
                .font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                .contentShape(Rectangle())
                if open {
                    DetailsView(trace: trace)
                        .transition(.opacity.combined(with: .offset(y: -6)))
                }
            }
        }
    }
}

/// Thinking (dim italic), one line per tool call (tap for its result), and a strip of screenshot thumbnails.
struct DetailsView: View {
    let trace: Trace
    // the env hooks only let the dev demo (--chats-demo) photograph the opened states
    @State private var thinkingOpen = ProcessInfo.processInfo.environment["CHATS_THINK_OPEN"] != nil
    @State private var openSteps: Set<String> = ProcessInfo.processInfo.environment["CHATS_OPEN_STEP"].map { Set([$0]) } ?? []

    private var shots: [String] { trace.screenshots.filter { FileManager.default.fileExists(atPath: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !trace.thinking.isEmpty { thinking }
            if let s = trace.spoken?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { channel("Spoken, not shown", s) }
            if let n = trace.notes?.trimmingCharacters(in: .whitespacesAndNewlines), !n.isEmpty { channel("Notes", n) }
            if !trace.steps.isEmpty { steps }
            if !trace.screenshots.isEmpty { screenshots }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.white.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.line, lineWidth: 1))
    }

    private func label(_ s: String) -> some View { Text(s).font(Theme.ui(11, .medium)).foregroundStyle(Theme.fg4) }

    /// Voice-only words and hidden notes from the reply's output channels.
    private func channel(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            label(title)
            Text(text).font(Theme.ui(12)).foregroundStyle(Theme.fg3)
                .lineSpacing(2)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var thinking: some View {
        let long = trace.thinking.count > 260
        return VStack(alignment: .leading, spacing: 4) {
            label("Thinking")
            Text(trace.thinking).font(Theme.ui(12)).italic().foregroundStyle(Theme.fg3)
                .lineSpacing(2)
                .lineLimit(long && !thinkingOpen ? 4 : nil)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if long {
                Button(thinkingOpen ? "Show less" : "Show more") {
                    withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) { thinkingOpen.toggle() }
                }
                .buttonStyle(.plain).font(Theme.ui(11)).foregroundStyle(Theme.fg4)
            }
        }
    }

    private var steps: some View {
        VStack(alignment: .leading, spacing: 5) {
            label("Steps")
            ForEach(trace.steps) { step in
                VStack(alignment: .leading, spacing: 3) {
                    Button {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                            if openSteps.contains(step.id) { openSteps.remove(step.id) } else { openSteps.insert(step.id) }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Text(step.title).font(Theme.ui(12)).foregroundStyle(Theme.fg2).lineLimit(1).layoutPriority(1)
                            if !step.input.isEmpty {
                                Text(step.input).font(Theme.ui(12)).foregroundStyle(Theme.fg4).lineLimit(1).truncationMode(.tail)
                            }
                            Spacer(minLength: 6)
                            Text(Self.duration(step.ms)).font(Theme.ui(11)).monospacedDigit().foregroundStyle(Theme.fg4)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if openSteps.contains(step.id) {
                        Text((step.output ?? "").isEmpty ? "No output" : step.output!)
                            .font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                            .lineSpacing(1.5)
                            .lineLimit(9)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 10).padding(.vertical, 2)
                            .overlay(alignment: .leading) { Rectangle().fill(Theme.lineStrong).frame(width: 1) }
                            .transition(.opacity)
                    }
                }
            }
        }
    }

    private var screenshots: some View {
        VStack(alignment: .leading, spacing: 6) {
            label("Screenshots")
            if shots.isEmpty {
                Text("These screenshots were removed after 14 days.").font(Theme.ui(11)).foregroundStyle(Theme.fg4)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(Array(shots.enumerated()), id: \.offset) { i, path in
                            Button { ScreenshotPreview.shared.show(paths: shots, index: i) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Thumb(path: path)
                                        .frame(width: 124, height: 78)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.lineStrong, lineWidth: 1))
                                    Text(ShotInfo.caption(path: path, index: i)).font(Theme.ui(10)).foregroundStyle(Theme.fg4).lineLimit(1)
                                        .frame(width: 124, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
        }
    }

    static func duration(_ ms: Int?) -> String {
        guard let ms else { return "\u{2026}" }
        return ms < 1000 ? "\(ms) ms" : String(format: "%.1f s", Double(ms) / 1000)
    }
}

/// "Display 2 \u{00B7} 2:41 PM" from the file name (display1, screen2, d3 ...) and the time it was saved.
enum ShotInfo {
    static func caption(path: String, index: Int) -> String {
        let name = (path as NSString).lastPathComponent
        var first = "Screenshot \(index + 1)"
        if let re = try? NSRegularExpression(pattern: #"(?i)(?:display|screen|disp|monitor|d)[-_ ]?(\d+)"#),
           let m = re.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)), let r = Range(m.range(at: 1), in: name) {
            first = "Display \(name[r])"
        }
        if let d = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
            let f = DateFormatter(); f.dateFormat = "h:mm:ss a"
            return first + " \u{00B7} " + f.string(from: d)
        }
        return first
    }
}

enum ThumbCache {
    private static let cache = NSCache<NSString, NSImage>()
    /// A downscaled copy via ImageIO, so a retina screenshot is never fully decoded for a thumbnail.
    static func image(_ path: String, maxPixel: Int) -> NSImage? {
        let key = "\(path)#\(maxPixel)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: maxPixel]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key)
        return img
    }
}

private struct Thumb: View {
    let path: String
    @State private var image: NSImage?
    var body: some View {
        ZStack {
            Rectangle().fill(Theme.fill3)
            if let image { Image(nsImage: image).resizable().scaledToFill() }
        }
        .clipped()
        .task(id: path) {
            let p = path
            image = await Task.detached(priority: .utility) { ThumbCache.image(p, maxPixel: 320) }.value
        }
    }
}
