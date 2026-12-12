import SwiftUI

/// What the agent is doing right now, as one compact line: a glyph, a title, and one short detail. Pure: derived from the
/// app state only, so the same line shows in the pill and in the large chat view and can be checked without a window.
struct LiveStatus: Equatable {
    enum Kind: Equatable { case idle, listening, hearing, thinking, tool, writing, speaking, interrupted, notHeard }
    var kind: Kind
    var title: String
    var detail: String?
    /// The active chat's name while the voice router is on (nil otherwise): the status line shows which chat a turn goes to.
    var chat: String? = nil

    static let idle = LiveStatus(kind: .idle, title: "", detail: nil)

    /// The reply words that were cut off by a barge-in when the model gave no specific text.
    static let genericUnheard = "the rest of the answer"

    static func make(phase: AppState.Phase, transcript: String, activity: String, speaking: Bool, reply: String,
                     replyIsLive: Bool, unheard: String?, voiceOnly: Bool, hasNotes: Bool) -> LiveStatus {
        let interrupted = !(unheard ?? "").isEmpty
        switch phase {
        case .hidden:
            return .idle
        case .notHeard:
            return LiveStatus(kind: .notHeard, title: "Didn\u{2019}t catch that", detail: "Try again, or type below")
        case .listening:
            if interrupted { return LiveStatus(kind: .interrupted, title: "Interrupted", detail: "Listening to you") }
            return transcript.isEmpty ? LiveStatus(kind: .listening, title: "Listening", detail: nil)
                                      : LiveStatus(kind: .hearing, title: "Hearing you", detail: nil)
        case .thinking:
            let a = activity.trimmingCharacters(in: .whitespaces)
            if a.isEmpty || a == "Thinking" { return LiveStatus(kind: .thinking, title: "Thinking", detail: nil) }
            if a == "Thinking harder" { return LiveStatus(kind: .thinking, title: "Thinking", detail: "Taking a closer look") }
            return LiveStatus(kind: .tool, title: a, detail: "Tool running")
        case .replying:
            if interrupted { return LiveStatus(kind: .interrupted, title: "Interrupted", detail: "The rest wasn\u{2019}t heard") }
            let shown = !reply.isEmpty
            let notes = hasNotes ? "Notes kept hidden" : nil
            func join(_ parts: String?...) -> String? {
                let p = parts.compactMap { $0 }
                return p.isEmpty ? nil : p.joined(separator: " \u{00B7} ")
            }
            if speaking {
                return LiveStatus(kind: .speaking, title: "Speaking",
                                  detail: join(shown ? "Also on screen" : (voiceOnly ? "Voice only, not shown" : nil), notes))
            }
            if replyIsLive && shown { return LiveStatus(kind: .writing, title: "Writing", detail: join("Text on screen", notes)) }
            if replyIsLive { return LiveStatus(kind: .thinking, title: "Thinking", detail: nil) }
            return .idle
        }
    }
}

extension AppState {
    var liveStatus: LiveStatus {
        var s = baseLiveStatus
        if phase == .listening, workHeld { s.detail = "Still working on the last one" }
        else if let n = notice, phase != .hidden {
            if s.kind == .idle { s = LiveStatus(kind: .listening, title: n, detail: nil) } else { s.detail = n }
        }
        if VoiceRouter.enabled {
            s.chat = chat.current.title
            if let n = routeNote, s.kind != .idle { s.detail = n }
        }
        return s
    }
    private var baseLiveStatus: LiveStatus {
        LiveStatus.make(phase: phase, transcript: transcript, activity: activity, speaking: speaking, reply: reply,
                        replyIsLive: replyIsLive, unheard: unheardNote, voiceOnly: voiceOnly, hasNotes: hasNotes)
    }
}

/// The glyph in front of the status title. Monochrome; the states differ by shape and motion, not colour.
struct StatusGlyph: View {
    let kind: LiveStatus.Kind
    var size: CGFloat = 14

    var body: some View {
        Group {
            switch kind {
            case .idle: Color.clear
            case .listening, .hearing: pulse
            case .thinking: dots
            case .tool: spinner
            case .writing: symbol("text.alignleft")
            case .speaking: symbol("speaker.wave.2.fill", pulsing: true)
            case .interrupted: symbol("hand.raised.fill")
            case .notHeard: symbol("questionmark.circle")
            }
        }
        .frame(width: size, height: size)
        .foregroundStyle(Theme.fg2)
    }

    private func symbol(_ name: String, pulsing: Bool = false) -> some View {
        Image(systemName: name).font(.system(size: size - 3, weight: .medium))
            .symbolEffect(.variableColor.iterative, isActive: pulsing)
    }

    private var pulse: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4
            ZStack {
                Circle().strokeBorder(Theme.fg2.opacity(0.55 * (1 - t)), lineWidth: 1).scaleEffect(0.45 + 0.55 * t)
                Circle().fill(Theme.fg1).frame(width: size * 0.38, height: size * 0.38)
            }
        }
    }

    private var dots: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { i in
                    let w = 0.5 + 0.5 * sin(t * 5.5 - Double(i) * 0.9)
                    Circle().fill(Theme.fg2).frame(width: 3.2, height: 3.2).opacity(0.35 + 0.65 * w).offset(y: -1.6 * w)
                }
            }
        }
    }

    private var spinner: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Circle().trim(from: 0, to: 0.72)
                .stroke(Theme.fg1, style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                .frame(width: size - 4, height: size - 4)
                .rotationEffect(.degrees(t.truncatingRemainder(dividingBy: 0.9) / 0.9 * 360))
        }
    }
}

/// Title over a one-line detail, left of the controls. The title and detail cross-fade when the state changes.
struct StatusLineView: View {
    let status: LiveStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if status.kind != .idle {
                HStack(spacing: 6) {
                    StatusGlyph(kind: status.kind)
                    Text(status.title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.fg1).lineLimit(1)
                }
                if let d = status.detail {
                    Text(d).font(Theme.ui(11)).foregroundStyle(Theme.fg4).lineLimit(1).padding(.leading, 20)
                }
            }
            if let chat = status.chat {
                HStack(spacing: 4) {
                    Image(systemName: "bubble.left").font(.system(size: 9, weight: .medium))
                    Text(chat).font(Theme.ui(11)).lineLimit(1)
                }
                .foregroundStyle(Theme.fg4).padding(.leading, status.kind == .idle ? 0 : 20)
            }
        }
        .id(status.kind)
        .transition(.opacity)
        .animation(.easeOut(duration: 0.18), value: status)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A quiet pulse after the last streamed word: the reply is still arriving.
struct StreamingMark: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate
            Circle().fill(Theme.fg3).frame(width: 5, height: 5)
                .opacity(0.35 + 0.65 * (0.5 + 0.5 * sin(t * 4.2)))
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

/// How a cut-off reply splits into what was heard and what was not.
enum InterruptSplit {
    /// (heard, unheard) when the unheard words are the tail of the shown text; nil when they cannot be told apart.
    static func split(text: String, unheard: String?) -> (heard: String, unheard: String)? {
        let u = (unheard ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !u.isEmpty, u != LiveStatus.genericUnheard, t.hasSuffix(u), t.count > u.count else { return nil }
        return (String(t.dropLast(u.count)).trimmingCharacters(in: .whitespacesAndNewlines), u)
    }
}

/// The cut-off part of a reply: a labelled, dimmed block under what was heard.
struct NotHeardNote: View {
    let unheard: String
    var body: some View {
        if unheard == LiveStatus.genericUnheard || unheard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Text("You spoke over me, so the rest wasn\u{2019}t heard.").font(Theme.ui(12)).foregroundStyle(Theme.fg4)
        } else {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1, style: .continuous).fill(Theme.lineStrong).frame(width: 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not heard, you spoke over me").font(Theme.ui(11, .medium)).foregroundStyle(Theme.fg4)
                    Text(RichMarkdown.plainText(unheard)).font(Theme.ui(13)).foregroundStyle(Theme.fg4)
                        .lineSpacing(2).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct UserBubble: View {
    let text: String
    var dim = false
    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 70)
            Text(text).font(Theme.ui(14)).foregroundStyle(dim ? Theme.fg3 : Theme.fg1)
                .lineSpacing(2)
                .textSelection(.enabled)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Theme.fill3))
                .opacity(dim ? 0.9 : 1)
        }
    }
}
