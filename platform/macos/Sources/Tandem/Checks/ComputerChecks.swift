import AppKit
import Foundation

enum ComputerChecks {
    static func run(_ args: [String]) async {
        var fails = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") { print("\(ok ? "PASS" : "FAIL") \(name) \(detail)"); if !ok { fails += 1 } }
        let words = ["Quarterly Report", "Revenue grew twelve percent", "Meeting notes for Friday"]
        let size = NSSize(width: 900, height: 300)
        let img = NSImage(size: size)
        img.lockFocus()
        NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
        for (i, w) in words.enumerated() {
            (w as NSString).draw(at: NSPoint(x: 40, y: 220 - CGFloat(i) * 80),
                                 withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: NSColor.black])
        }
        img.unlockFocus()
        let path = NSTemporaryDirectory() + "tandem-ocr-check-\(getpid()).png"
        defer { try? FileManager.default.removeItem(atPath: path) }
        if let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        let t0 = Date()
        let blocks = ScreenOCR.recognize(path: path)
        let text = ScreenOCR.readingOrder(blocks)
        print(String(format: "ocr %.2fs:\n%@", Date().timeIntervalSince(t0), text))
        for w in words { check("recovers '\(w)'", text.lowercased().contains(w.lowercased())) }
        let order = words.compactMap { text.lowercased().range(of: $0.lowercased())?.lowerBound }
        check("reading order", order == order.sorted() && order.count == 3)
        check("windows json parses", (try? JSONSerialization.jsonObject(with: Data(ScreenOCR.windowsJSON().utf8))) is [Any])
        check("prompt <= 100 words", ComputerPrompt.text.split(separator: " ").count <= 100)
        print(fails == 0 ? "computer checks: all passed" : "computer checks: \(fails) FAILED")
    }
}
