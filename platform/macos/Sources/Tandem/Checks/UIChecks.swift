import SwiftUI
import AppKit

/// `Tandem --selftest ui`: the live status line for every state, the heard / not heard split, the legacy pill's plain text
/// (no raw markdown markers), and that the mascot never draws outside its canvas nor outside the pill's top-left safe area
/// in any mood (rendered offscreen with ImageRenderer, no window involved).
enum UIChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = run(); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run() -> Bool {
        var fails = 0, passes = 0
        func check(_ ok: Bool, _ what: String) { if ok { passes += 1 } else { fails += 1; print("FAIL " + what) } }
        func st(_ phase: AppState.Phase, transcript: String = "", activity: String = "", speaking: Bool = false, reply: String = "",
                live: Bool = false, unheard: String? = nil, voiceOnly: Bool = false, notes: Bool = false) -> LiveStatus {
            LiveStatus.make(phase: phase, transcript: transcript, activity: activity, speaking: speaking, reply: reply,
                            replyIsLive: live, unheard: unheard, voiceOnly: voiceOnly, hasNotes: notes)
        }

        // 1. status line
        check(st(.hidden).kind == .idle, "hidden is idle")
        check(st(.listening).kind == .listening && st(.listening).title == "Listening", "listening")
        check(st(.listening, transcript: "what is").kind == .hearing, "hearing with a transcript")
        check(st(.thinking).kind == .thinking && st(.thinking, activity: "Thinking").detail == nil, "thinking")
        check(st(.thinking, activity: "Thinking harder").detail != nil, "thinking harder has a detail")
        let tool = st(.thinking, activity: "Searching the graph")
        check(tool.kind == .tool && tool.title == "Searching the graph" && tool.detail == "Tool running", "tool running names the tool")
        check(st(.replying, speaking: true, reply: "Hi", live: true).detail == "Also on screen", "speaking with shown text")
        check(st(.replying, speaking: true, reply: "", live: true, voiceOnly: true).detail == "Voice only, not shown", "speaking voice-only")
        check(st(.replying, speaking: true, reply: "", live: true, voiceOnly: false).detail == nil, "speaking, nothing known")
        check((st(.replying, speaking: true, reply: "", voiceOnly: true, notes: true).detail ?? "").contains("Notes kept hidden"), "hidden notes are named")
        check(st(.replying, reply: "Hi", live: true).kind == .writing, "streaming text, not speaking: writing")
        check(st(.replying, reply: "Hi", live: false).kind == .idle, "finished and silent is idle")
        check(st(.replying, reply: "Hi", unheard: "the rest").kind == .interrupted, "interrupted while replying")
        check(st(.listening, unheard: "the rest").kind == .interrupted, "interrupted while listening")
        check(st(.notHeard).kind == .notHeard, "not heard")
        // every phase x flag combination yields a title for every non-idle kind (totality)
        for p in [AppState.Phase.hidden, .listening, .thinking, .replying, .notHeard] {
            for sp in [false, true] { for lv in [false, true] { for vo in [false, true] {
                let s = st(p, transcript: "x", activity: "Reading notes.md", speaking: sp, reply: "r", live: lv, voiceOnly: vo, notes: vo)
                check(s.kind == .idle || !s.title.isEmpty, "title present \(p) sp=\(sp) lv=\(lv)")
            } } }
        }

        // 2. heard / not heard
        let a = InterruptSplit.split(text: "Version two adds the island. It also fixes a bug.", unheard: "It also fixes a bug.")
        check(a?.heard == "Version two adds the island." && a?.unheard == "It also fixes a bug.", "split at the tail")
        check(InterruptSplit.split(text: "Version two adds", unheard: "fixes a bug.") == nil, "unheard not in text: no split")
        check(InterruptSplit.split(text: "Hi", unheard: LiveStatus.genericUnheard) == nil, "generic unheard: no split")
        check(InterruptSplit.split(text: "Hi", unheard: nil) == nil && InterruptSplit.split(text: "Hi", unheard: "") == nil, "no unheard: no split")
        check(InterruptSplit.split(text: "all of it", unheard: "all of it") == nil, "nothing heard: no split")

        // 3. legacy pill: no raw markers
        let md = "Your build is **slow** because of `resolve`.\n\n- Keep *cache*\n- Pin it"
        let plain = RichMarkdown.plainText(md)
        check(!plain.contains("**") && !plain.contains("`") && plain.contains("slow") && plain.contains("resolve"), "plain text drops ** and `")

        // 4. mascot extent in every mood
        let side: CGFloat = 44, pad = MascotRig.pad
        let canvas = side * pad, margin = (canvas - side) / 2          // the canvas overhangs the layout frame by this much
        var worstTop: CGFloat = 0, worstSide: CGFloat = 0, edge = 0
        for mood in MascotMood.allCases {
            let rig = MascotRig()
            var maxUp: CGFloat = 0, maxLeft: CGFloat = 0
            for f in 0..<150 {
                let t = 1000 + Double(f) / 60
                let r = ImageRenderer(content: Canvas { ctx, size in
                    var c = ctx
                    rig.frame(&c, size: size, t: t, source: .fixed(mood, f % 40 < 20 ? 0.8 : 0.1, f % 40 < 20 ? 0.8 : 0.1))
                }.frame(width: canvas, height: canvas))
                r.scale = 2
                r.isOpaque = false
                guard let cg = r.cgImage else { check(false, "render \(mood)"); break }
                let rep = NSBitmapImageRep(cgImage: cg)
                guard let data = rep.bitmapData else { continue }
                let w = rep.pixelsWide, h = rep.pixelsHigh, bpp = rep.samplesPerPixel
                func alpha(_ x: Int, _ y: Int) -> UInt8 { data[(y * rep.bytesPerRow) + x * bpp + (bpp - 1)] }
                var top = h, left = w
                for y in 0..<h { for x in 0..<w where alpha(x, y) > 12 { top = min(top, y); left = min(left, x) } }
                if top < 1 || left < 1 { edge += 1 }                             // ink touching the canvas border: clipped by the canvas itself
                maxUp = max(maxUp, margin - CGFloat(top) / 2)                     // pt the mascot rises above its layout frame
                maxLeft = max(maxLeft, margin - CGFloat(left) / 2)
            }
            worstTop = max(worstTop, maxUp); worstSide = max(worstSide, maxLeft)
        }
        // the header places the mascot 16 pt from the left, 19 - 3 = 16 pt from the top of the pill
        print(String(format: "mascot: worst rise above its frame %.1f pt (room %.1f), worst reach left %.1f pt (room %.1f); canvas-edge hits %d",
                     worstTop, 16.0, worstSide, 16.0, edge))
        check(edge == 0, "no mascot ink on the canvas border in any mood")
        check(worstTop < 16 - 1, "mascot stays at least 1 pt inside the pill top")
        check(worstSide < 16 - 1, "mascot stays at least 1 pt inside the pill left edge")

        print("ui checks: \(passes) passed, \(fails) failed")
        return fails == 0
    }
}
