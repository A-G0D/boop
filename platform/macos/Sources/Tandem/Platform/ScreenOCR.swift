import AppKit
import Foundation
import Vision

/// On-device text recognition for the "screen context" tools. Images are read from a path and never kept.
enum ScreenOCR {
    /// Recognised text blocks; x/y/w/h are normalised 0...1 with the origin at the TOP-left.
    static func recognize(path: String) -> [(text: String, x: Double, y: Double, w: Double, h: Double)] {
        let url = URL(fileURLWithPath: path)
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = ["en-US"]
        let handler = VNImageRequestHandler(url: url, options: [:])
        do { try handler.perform([req]) } catch { return [] }
        var out: [(text: String, x: Double, y: Double, w: Double, h: Double)] = []
        for o in req.results ?? [] {
            guard let c = o.topCandidates(1).first else { continue }
            let b = o.boundingBox
            out.append((c.string, Double(b.minX), Double(1 - b.maxY), Double(b.width), Double(b.height)))
        }
        return out
    }

    /// Reading-order text: blocks on one visual line are joined left to right, large vertical gaps start a new paragraph.
    static func readingOrder(_ blocks: [(text: String, x: Double, y: Double, w: Double, h: Double)]) -> String {
        let sorted = blocks.sorted { ($0.y + $0.h / 2) < ($1.y + $1.h / 2) }
        var lines: [[(text: String, x: Double, y: Double, w: Double, h: Double)]] = []
        for b in sorted {
            if var last = lines.last, let ref = last.first {
                let mid = b.y + b.h / 2, refMid = ref.y + ref.h / 2
                if abs(mid - refMid) < max(b.h, ref.h) * 0.5 {
                    last.append(b); lines[lines.count - 1] = last; continue
                }
            }
            lines.append([b])
        }
        var text = ""
        var prevBottom: Double? = nil, prevH = 0.0
        for var line in lines {
            line.sort { $0.x < $1.x }
            let top = line.map { $0.y }.min() ?? 0
            let h = line.map { $0.h }.max() ?? 0
            if let pb = prevBottom, top - pb > prevH * 1.2 { text += "\n" }
            text += line.map { $0.text }.joined(separator: "  ") + "\n"
            prevBottom = line.map { $0.y + $0.h }.max(); prevH = h
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// On-screen windows as JSON (owner app, title when Screen Recording allows it, bounds, layer, id, frontmost flag).
    static func windowsJSON() -> String {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let opts: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        let list = (CGWindowListCopyWindowInfo(opts, kCGNullWindowID) as? [[String: Any]]) ?? []
        var out: [[String: Any]] = []
        var frontSeen = false
        for w in list {
            let pid = (w[kCGWindowOwnerPID as String] as? Int32) ?? 0
            let layer = (w[kCGWindowLayer as String] as? Int) ?? 0
            var isFront = false
            if layer == 0, pid == front, !frontSeen { isFront = true; frontSeen = true }
            let b = (w[kCGWindowBounds as String] as? [String: Double]) ?? [:]
            out.append([
                "owner": (w[kCGWindowOwnerName as String] as? String) ?? "",
                "title": (w[kCGWindowName as String] as? String) ?? "",
                "id": (w[kCGWindowNumber as String] as? Int) ?? 0,
                "pid": Int(pid), "layer": layer, "frontmost": isFront,
                "bounds": ["x": Int(b["X"] ?? 0), "y": Int(b["Y"] ?? 0), "w": Int(b["Width"] ?? 0), "h": Int(b["Height"] ?? 0)],
            ])
        }
        let data = (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
