import Foundation

/// Removes `[screenshot: ...]` lines the model may repeat from tool output, across arbitrary delta splits.
struct ScreenshotMarkerFilter {
    private var held = ""        // text of the current line that might still turn into a marker
    private var inside = false   // currently swallowing a marker up to its closing bracket
    private static let tag = "[screenshot:"

    mutating func reset() { held = ""; inside = false }

    mutating func feed(_ s: String) -> String {
        var out = ""
        for ch in s {
            if inside { if ch == "]" { inside = false }; continue }
            if held.isEmpty && ch != "[" { out.append(ch); continue }
            held.append(ch)
            if Self.tag.hasPrefix(held) {
                if held == Self.tag { inside = true; held = "" }
            } else { out += held; held = "" }
        }
        return out
    }
}
