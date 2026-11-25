import SwiftUI

/// Source of truth for Boop's look. Mirrors docs/DESIGN.md; if the two disagree, fix the doc and this file together.
/// Not wired into the views yet: `Theme` (Theme.swift) still backs the shipping UI and its values here are identical
/// for the dark set, so migrating a view is a rename. Do not add a token that has no use in DESIGN.md.
enum DesignTokens {

    // MARK: color

    /// A light/dark pair. The glass UI is dark today; the light set is for the settings/setup windows and Windows light mode.
    struct Pair {
        var dark: (r: Double, g: Double, b: Double, a: Double)
        var light: (r: Double, g: Double, b: Double, a: Double)

        func color(dark isDark: Bool) -> Color {
            let c = isDark ? dark : light
            return Color(.sRGB, red: c.r, green: c.g, blue: c.b, opacity: c.a)
        }
        /// Resolves with the system appearance (macOS 13+).
        var dynamic: Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let c = isDark ? self.dark : self.light
                return NSColor(srgbRed: c.r, green: c.g, blue: c.b, alpha: c.a)
            })
        }
    }

    enum Colors {
        // Text: white-alpha on dark glass, ink-alpha on light. Contrast is measured at the worst case: the tint over a white wallpaper.
        static let text1 = Pair(dark: (1, 1, 1, 0.93), light: (0.09, 0.09, 0.10, 0.92))   // primary
        static let text2 = Pair(dark: (1, 1, 1, 0.80), light: (0.09, 0.09, 0.10, 0.76))   // secondary, body in dim contexts
        static let text3 = Pair(dark: (1, 1, 1, 0.70), light: (0.09, 0.09, 0.10, 0.68))   // tertiary, live-transcript dim
        static let text4 = Pair(dark: (1, 1, 1, 0.62), light: (0.09, 0.09, 0.10, 0.62))   // captions; the floor, 4.7:1 over a white wallpaper
        // NOTE: Theme.fg3/fg4 are 0.58/0.48, which measure 4.3:1 and 3.5:1 over a white wallpaper (tint 0.80). These raise them.

        static let fill = Pair(dark: (1, 1, 1, 0.09), light: (0, 0, 0, 0.06))              // user bubble, selected row, pressed
        static let fillSubtle = Pair(dark: (1, 1, 1, 0.05), light: (0, 0, 0, 0.035))       // code block, details card, hover row
        static let line = Pair(dark: (1, 1, 1, 0.07), light: (0, 0, 0, 0.08))              // hairline on glass
        static let lineStrong = Pair(dark: (1, 1, 1, 0.12), light: (0, 0, 0, 0.14))        // quote bar, thumbnail edge, focus-less outlines

        /// The glass tint (Theme.glassTint). Dark and dense enough that a bright page behind does not wash the text out.
        static let glassTint = Pair(dark: (0.10, 0.105, 0.11, 0.80), light: (0.97, 0.97, 0.975, 0.78))

        /// The one accent: muted violet #8B7CF0. Used for focus ring, the confirm default action, and the mascot ear-inner
        /// while listening. Never for status, never as a fill behind text, never in a gradient.
        static let accent = Pair(dark: (0.545, 0.486, 0.941, 1), light: (0.400, 0.340, 0.820, 1))   // dark: 5.1:1 over black wallpaper, 2.7:1 over white (non-text only, pair with a 2 pt ring); light: 5.2:1

        /// Send / primary button: near-white disc on dark, near-black on light.
        static let action = Pair(dark: (0.93, 0.93, 0.94, 1), light: (0.09, 0.09, 0.10, 1))
        static let actionFg = Pair(dark: (0.23, 0.23, 0.24, 1), light: (0.97, 0.97, 0.98, 1))

        /// Destructive confirm only. Everything else stays monochrome; state is told by shape and motion, not colour.
        static let danger = Pair(dark: (1.0, 0.45, 0.42, 1), light: (0.72, 0.13, 0.12, 1))

        // The mascot body, so it reads on both the dark glass and a light window.
        static let mascotBody = Pair(dark: (0.965, 0.965, 0.972, 1), light: (0.965, 0.965, 0.972, 1))
        static let mascotInk = Pair(dark: (0.09, 0.09, 0.10, 1), light: (0.09, 0.09, 0.10, 1))
    }

    // MARK: type

    enum Typography {
        /// Inter if installed/bundled, system otherwise (RichText already falls back; `font` does it for everyone).
        static let family = "Inter"
        static let caption = Spec(size: 11, weight: .regular, line: 14)      // timestamps, status detail, links like Details
        static let captionStrong = Spec(size: 11, weight: .medium, line: 14) // block labels ("Not heard, you spoke over me")
        static let small = Spec(size: 12, weight: .regular, line: 16)        // quiet buttons, not-heard fallback, code
        static let body = Spec(size: 14, weight: .regular, line: 20)         // messages (line spacing 2)
        static let bodySmall = Spec(size: 13, weight: .regular, line: 18)    // dim blocks, tool lines, empty state
        static let title = Spec(size: 13, weight: .medium, line: 18)         // status title
        static let row = Spec(size: 14, weight: .medium, line: 20)           // list rows, headings in rich text
        static let mono = Spec(size: 12.5, weight: .regular, line: 18, mono: true)

        struct Spec {
            let size: CGFloat, weight: Font.Weight, line: CGFloat
            var mono = false
            var font: Font {
                if mono { return .system(size: size, weight: weight, design: .monospaced) }
                if Typography.interAvailable { return .custom(Typography.family, size: size).weight(weight) }
                return .system(size: size, weight: weight)
            }
            /// SwiftUI lineSpacing is extra leading, not line height.
            var lineSpacing: CGFloat { max(0, line - size * 1.2) }
        }
        static let interAvailable: Bool = {
            #if canImport(AppKit)
            return NSFont(name: family, size: 12) != nil
            #else
            return false
            #endif
        }()
    }

    // MARK: space and shape (4 pt grid)

    enum Space {
        static let hair: CGFloat = 1
        static let xxs: CGFloat = 2, xs: CGFloat = 4, sm: CGFloat = 6, md: CGFloat = 8
        static let lg: CGFloat = 12, xl: CGFloat = 16, xxl: CGFloat = 20, xxxl: CGFloat = 24
        static let gutter: CGFloat = 20       // message column inset in the pill
        static let controlPad: CGFloat = 16   // reply field inset
    }

    /// All corners are `.continuous`. Concentric rule: inner radius = outer radius minus the padding between them.
    enum Radius {
        static let tick: CGFloat = 1          // quote bar, hairline ends
        static let chip: CGFloat = 10         // thumbnail, tool chip
        static let block: CGFloat = 12        // code block
        static let row: CGFloat = 14          // list row, hover row
        static let card: CGFloat = 16         // details card, confirm dialog inner card
        static let bubble: CGFloat = 18       // user bubble
        static let pill: CGFloat = 32         // the pill and expanded chat (capsule at rest height)
        static let capsule: CGFloat = .infinity // reply field, buttons
    }

    enum Size {
        static let pillWidth: CGFloat = 460
        static let pillMaxBody: CGFloat = 360
        static let mascotPill: CGFloat = 44
        static let mascotRest: CGFloat = 58
        static let statusGlyph: CGFloat = 14
        static let voiceIcon: CGFloat = 28
        static let hitMin: CGFloat = 28       // minimum pointer target; 44 pt on touch (Windows tablets)
        static let hairline: CGFloat = 1
    }

    // MARK: shadow

    enum Shadow {
        /// Floating surfaces only (pill, expanded chat, dialogs). Nothing inside the glass casts a shadow.
        static let float = (color: Color.black.opacity(0.30), radius: CGFloat(18), y: CGFloat(8))
    }

    // MARK: motion

    /// Springs are (response, dampingFraction). Durations are seconds. See DESIGN.md "Motion".
    enum Motion {
        static let appear = Animation.spring(response: 0.52, dampingFraction: 0.72)    // pill pops out of the notch
        static let morph = Animation.spring(response: 0.55, dampingFraction: 0.80)     // pill -> expanded chat
        static let resize = Animation.spring(response: 0.50, dampingFraction: 0.80)    // pill grows with the conversation
        static let reveal = Animation.spring(response: 0.42, dampingFraction: 0.86)    // Chats/Back, Details open
        static let settle = Animation.spring(response: 0.38, dampingFraction: 0.82)    // input appears, width follows text
        static let tick = Animation.spring(response: 0.30, dampingFraction: 0.90)      // "Copied", toggles

        static let fade: Animation = .easeOut(duration: 0.16)       // layer swaps
        static let status: Animation = .easeOut(duration: 0.18)     // status title cross-fade
        static let hover: Animation = .easeOut(duration: 0.12)
        static let scroll: Animation = .easeOut(duration: 0.25)
        static let dismiss: Animation = .easeIn(duration: 0.14)     // leaving is faster than arriving

        /// Ambient loops (listening pulse 1.4 s, thinking dots, spinner 0.9 s, streaming mark ~1.5 s).
        static let pulsePeriod: Double = 1.4
        static let spinnerPeriod: Double = 0.9
        static let ambientFPS: Double = 30   // status glyph loops need no more; the mascot and voice icon run at 60
        static let unheardDelay: Double = 0.35 // wait for the pill to finish growing before scrolling to a newly opened block
    }

    /// Reduce-motion substitute: springs become a plain fade, loops become a static or very slow opacity change.
    static func animation(_ a: Animation, reduceMotion: Bool) -> Animation? {
        reduceMotion ? .easeOut(duration: 0.12) : a
    }

    // MARK: glass

    enum Glass {
        /// macOS 26+: Liquid Glass tinted with `glassTint`, 1 pt `line` stroke. Earlier: ultraThinMaterial + tint + `lineStrong` stroke.
        /// Windows: acrylic/Mica-alt behind the same tint, 1 px `line` stroke, same radii. No blur-on-blur: glass never sits on glass.
        static let tintAlpha: Double = 0.80
        static let stroke: CGFloat = 1
        static let maxNesting = 1
    }

    // MARK: state language

    /// How each voice state is shown in the status line. One glyph, one title, one optional detail: shape and motion differ, colour does not.
    enum VoiceState: CaseIterable {
        case idle, listening, hearing, thinking, tool, writing, speaking, interrupted, notHeard, confirming

        var glyph: String {
            switch self {
            case .idle: return ""
            case .listening, .hearing: return "pulse ring"          // ring expands and fades, 1.4 s
            case .thinking: return "three dots"                     // phase-offset wave
            case .tool: return "arc spinner"                        // 0.9 s per turn
            case .writing: return "text.alignleft"
            case .speaking: return "speaker.wave.2.fill"            // variable-colour sweep
            case .interrupted: return "hand.raised.fill"
            case .notHeard: return "questionmark.circle"
            case .confirming: return "return"                       // static; a question waiting is not an animation
            }
        }
        var title: String {
            switch self {
            case .idle: return ""
            case .listening: return "Listening"
            case .hearing: return "Hearing you"
            case .thinking: return "Thinking"
            case .tool: return "<tool in plain words>"
            case .writing: return "Writing"
            case .speaking: return "Speaking"
            case .interrupted: return "Interrupted"
            case .notHeard: return "Didn\u{2019}t catch that"
            case .confirming: return "Waiting for your yes"
            }
        }
        /// Whether the state may loop. Under Reduce Motion, looping states render a static glyph.
        var loops: Bool {
            switch self {
            case .listening, .hearing, .thinking, .tool, .speaking: return true
            default: return false
            }
        }
    }
}

// MARK: - Review helpers (debug builds only; used by the checklist in docs/DESIGN.md)

#if DEBUG
extension DesignTokens {
    /// WCAG relative luminance contrast of two sRGB colours (alpha already flattened onto the backdrop).
    static func contrast(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
        func lin(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        func lum(_ c: (r: Double, g: Double, b: Double)) -> Double { 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b) }
        let l1 = lum(a), l2 = lum(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
    /// Flatten a foreground with alpha over an opaque backdrop.
    static func flatten(_ fg: (r: Double, g: Double, b: Double, a: Double), over bg: (r: Double, g: Double, b: Double)) -> (r: Double, g: Double, b: Double) {
        (fg.r * fg.a + bg.r * (1 - fg.a), fg.g * fg.a + bg.g * (1 - fg.a), fg.b * fg.a + bg.b * (1 - fg.a))
    }
    /// Text tokens must keep >= 4.5:1 on the darkest and lightest realistic glass (tint over white wallpaper, tint over black).
    static func textContrastReport() -> [(String, Double)] {
        let t = Colors.glassTint.dark
        let wallpaperWhite = flatten((t.r, t.g, t.b, t.a), over: (1, 1, 1))
        return [("text1", Colors.text1), ("text2", Colors.text2), ("text3", Colors.text3), ("text4", Colors.text4)].map { name, p in
            (name, contrast(flatten(p.dark, over: wallpaperWhite), wallpaperWhite))
        }
    }
}
#endif
