import SwiftUI
import AppKit

// Setup flow, part 3: the single window. Theme tokens only: white-alpha on dark glass, one muted accent, no gradients.

struct SetupFlowView: View {
    @ObservedObject var model: SetupFlowModel
    @ObservedObject var chooser: ModelChooser
    /// Demo snapshots render the view tree without the window server's blur, so they get a flat dark backdrop instead.
    nonisolated(unsafe) static var demoBackdrop = false
    init(model: SetupFlowModel) { self.model = model; self.chooser = model.chooser }
    @ObservedObject var models: SetupModelStatus = .shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            strip.padding(.top, 14)
            ScrollView {
                card.padding(.top, 22).frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.hidden)
            Spacer(minLength: 8)
            modelBar.padding(.bottom, 14)
            footer
        }
        .padding(22)
        .frame(width: 460, height: 600)
        .background { if Self.demoBackdrop { RoundedRectangle(cornerRadius: 26, style: .continuous).fill(Color(white: 0.13)) } }
        .tandemGlass(cornerRadius: 26)
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.38, dampingFraction: 0.86), value: model.progress.stepID)
    }

    // MARK: header and strip

    private var header: some View {
        HStack {
            Text("Step \(model.index + 1) of \(model.steps.count)")
                .font(Theme.ui(12, .medium)).foregroundStyle(Theme.fg4)
            Spacer()
            Button(action: model.later) {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.fg3).frame(width: 24, height: 24)
                    .background(Circle().fill(Theme.fill3))
            }
            .buttonStyle(.plain).help("Finish later")
        }
    }

    private var strip: some View {
        HStack(spacing: 4) {
            ForEach(model.steps.indices, id: \.self) { i in
                Capsule()
                    .fill(fill(model.marker(i)))
                    .frame(height: 3)
                    .onTapGesture { if i < model.index { model.goto(i) } }
            }
        }
    }
    private func fill(_ m: SetupFlowModel.Marker) -> Color {
        switch m {
        case .done: return Theme.fg2
        case .skipped: return Theme.fg4.opacity(0.5)
        case .current: return Theme.accent
        case .todo: return Theme.lineStrong
        }
    }

    // MARK: step card

    private var card: some View {
        let s = model.step
        return VStack(alignment: .leading, spacing: 14) {
            Image(systemName: s.symbol)
                .font(.system(size: 22, weight: .medium)).foregroundStyle(Theme.fg1)
                .frame(width: 52, height: 52)
                .background(RoundedRectangle(cornerRadius: 15, style: .continuous).fill(Theme.fill3))
            Text(s.title).font(Theme.ui(24, .semibold)).foregroundStyle(Theme.fg1)
            Text(s.blurb).font(Theme.ui(14)).foregroundStyle(Theme.fg2).fixedSize(horizontal: false, vertical: true)
            if !s.enables.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("This turns on").font(Theme.ui(12, .medium)).foregroundStyle(Theme.fg4)
                    ForEach(s.enables, id: \.self) { e in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Circle().fill(Theme.fg4).frame(width: 4, height: 4).offset(y: -2)
                            Text(e).font(Theme.ui(13)).foregroundStyle(Theme.fg2)
                        }
                    }
                }
            }
            switch s.kind {
            case .apiKey: keyEntry
            case .permissions: rows(s)
            case .test: wakeTest
            case .models: ModelsPanel(chooser: chooser)
            case .intro: EmptyView()
            }
            if let p = s.privacy {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(Theme.fg4).padding(.top, 3)
                    Text(p).font(Theme.ui(12)).foregroundStyle(Theme.fg3).fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.restartHint { restartCard }
        }
        .id(s.id)
        .transition(.opacity)
    }

    @ViewBuilder private func rows(_ s: SetupStep) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(s.rows.enumerated()), id: \.offset) { i, kind in
                if i > 0 { Rectangle().fill(Theme.line).frame(height: 1) }
                PermRow(kind: kind, state: model.state(kind),
                        onAllow: { model.allow(kind) },
                        onToggleLogin: { model.toggleLoginItem($0) })
            }
        }
        .padding(.horizontal, 14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.fill3.opacity(0.6)))
    }

    private var keyEntry: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.state(.apiKey).isGranted {
                SetupStatusDot(text: "Saved in your Keychain", on: true)
            } else {
                HStack(spacing: 8) {
                    SecureField("sk-...", text: $model.keyDraft)
                        .textFieldStyle(.plain).font(Theme.ui(13)).foregroundStyle(Theme.fg1)
                        .padding(.horizontal, 12).padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.fill3))
                        .onSubmit { model.saveKey() }
                    SetupPrimaryButton(title: "Save", enabled: !model.keyDraft.isEmpty) { model.saveKey() }
                }
            }
            if model.keyBusy { Text("Checking with DeepSeek").font(Theme.ui(12)).foregroundStyle(Theme.fg4) }
            if let m = model.keyMessage { Text(m).font(Theme.ui(12)).foregroundStyle(Theme.fg2) }
        }
    }

    private var wakeTest: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.heardWake {
                SetupStatusDot(text: "Heard you. You are set.", on: true)
            } else if models.phase == .ready {
                SetupStatusDot(text: "Listening. Say \u{201C}\(SetupFlowCopy.wakePhrase)\u{201D}.", on: false)
            } else {
                SetupStatusDot(text: "Waiting for the speech models to finish", on: false)
            }
        }
    }

    private var restartCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Turned it on? macOS applies Screen Recording to a fresh launch. Restart \(SetupFlowCopy.agentName) and setup resumes here.")
                .font(Theme.ui(13)).foregroundStyle(Theme.fg2).fixedSize(horizontal: false, vertical: true)
            SetupPrimaryButton(title: "Restart \(SetupFlowCopy.agentName)", enabled: true) { model.restartApp() }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.fill3))
    }

    // MARK: model progress and footer

    private var modelBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(models.label).font(Theme.ui(12)).foregroundStyle(Theme.fg3).lineLimit(1)
                Spacer()
                if models.phase != .waiting { Text("\(Int(models.fraction * 100))%").font(Theme.ui(12)).foregroundStyle(Theme.fg4) }
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.lineStrong)
                    Capsule().fill(models.phase == .ready ? Theme.fg2 : Theme.accent).frame(width: g.size.width * models.fraction)
                }
            }
            .frame(height: 3)
            .animation(.easeOut(duration: 0.4), value: models.fraction)
        }
    }

    private var footer: some View {
        let s = model.step
        let done = model.isSatisfied(s)
        return HStack {
            if model.index > 0 {
                SetupTextButton(title: "Back") { model.back() }
            }
            Spacer()
            if s.kind == .test {
                SetupTextButton(title: done ? "" : "Skip test") { model.finish() }.opacity(done ? 0 : 1)
                SetupPrimaryButton(title: "Finish", enabled: true) { model.finish() }
            } else if s.kind == .models {
                if done { SetupPrimaryButton(title: "Continue", enabled: true) { model.next() } }
                else if chooser.canDownload {
                    SetupPrimaryButton(title: chooser.pendingMB > 0 ? "Download \(ModelsPanel.size(chooser.pendingMB))" : "Use installed models", enabled: true) { chooser.approveAndDownload() }
                }
            } else if s.kind == .intro {
                SetupPrimaryButton(title: "Start", enabled: true) { model.next() }
            } else {
                if !s.required && !done { SetupTextButton(title: "Skip") { model.skip() } }
                if done {
                    SetupPrimaryButton(title: "Continue", enabled: true) { model.next() }
                } else if s.kind == .permissions, s.rows.count == 1, let k = s.rows.first {
                    SetupPrimaryButton(title: Self.verb(k, model.state(k)), enabled: true) { model.allow(k) }
                }
                else if s.kind == .permissions { SetupPrimaryButton(title: "Continue", enabled: true) { model.next() } }
            }
        }
        .frame(height: 34)
    }

    static func verb(_ k: PermissionKind, _ st: PermState) -> String {
        switch st {
        case .denied, .restricted, .stale: return "Open System Settings"
        default: return k == .fullDisk || k == .screenRecording ? "Open System Settings" : "Allow"
        }
    }
}

private struct PermRow: View {
    let kind: PermissionKind
    let state: PermState
    let onAllow: () -> Void
    let onToggleLogin: (Bool) -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).font(Theme.ui(14, .medium)).foregroundStyle(Theme.fg1)
                if let note { Text(note).font(Theme.ui(11)).foregroundStyle(Theme.fg4) }
            }
            Spacer()
            if state.isGranted {
                SetupStatusDot(text: "On", on: true)
            } else if state == .unavailable, case .automation = kind {
                Text("Open the app first").font(Theme.ui(12)).foregroundStyle(Theme.fg4)
            } else {
                SetupSmallButton(title: SetupFlowView.verb(kind, state), action: onAllow)
            }
        }
        .padding(.vertical, 10)
    }
    private var note: String? {
        switch state {
        case .denied: return "Off. Turn it on in System Settings."
        case .stale: return "Listed for an older build. Remove and re-add it."
        case .restricted: return "Blocked by a profile on this Mac."
        default: return nil
        }
    }
}

struct SetupStatusDot: View {
    let text: String
    let on: Bool
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(on ? Theme.fg1 : Color.clear).overlay(Circle().stroke(Theme.fg3, lineWidth: on ? 0 : 1)).frame(width: 7, height: 7)
            Text(text).font(Theme.ui(12.5, .medium)).foregroundStyle(on ? Theme.fg1 : Theme.fg3)
        }
    }
}

struct SetupPrimaryButton: View {
    let title: String
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.ui(13, .semibold)).foregroundStyle(Theme.sendFg)
                .padding(.horizontal, 16).frame(height: 32)
                .background(Capsule().fill(Theme.send.opacity(enabled ? 1 : 0.4)))
        }
        .buttonStyle(.plain).disabled(!enabled)
    }
}
struct SetupSmallButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.ui(12, .medium)).foregroundStyle(Theme.fg1)
                .padding(.horizontal, 12).frame(height: 26)
                .background(Capsule().fill(Theme.fill3)).overlay(Capsule().stroke(Theme.lineStrong, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }
}
struct SetupTextButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Text(title).font(Theme.ui(13, .medium)).foregroundStyle(Theme.fg3).padding(.horizontal, 10).frame(height: 32)
        }
        .buttonStyle(.plain)
    }
}


/// The "Speech models" step body: machine summary, recommended pack with sizes, what each pack changes, advanced per-model toggles, progress.
struct ModelsPanel: View {
    @ObservedObject var chooser: ModelChooser

    static func size(_ mb: Double) -> String { mb >= 1024 ? String(format: "%.1f GB", mb / 1024) : String(format: "%.0f MB", mb) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(chooser.hw.summary).font(Theme.ui(12)).foregroundStyle(Theme.fg4).fixedSize(horizontal: false, vertical: true)
            if let rec = chooser.recommendation, chooser.catalog != nil {
                Text(rec.reason).font(Theme.ui(13)).foregroundStyle(Theme.fg2).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    ForEach(Array(rec.options.filter { $0.available }.enumerated()), id: \.offset) { i, o in
                        if i > 0 { Rectangle().fill(Theme.line).frame(height: 1) }
                        packRow(o, recommended: o.pack.id == rec.recommendedID)
                    }
                }
                .padding(.horizontal, 14)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.fill3.opacity(0.6)))
                if rec.options.contains(where: { !$0.available }) {
                    Text("Not available yet: " + rec.options.filter { !$0.available }.map { $0.pack.name }.joined(separator: ", ") + ".")
                        .font(Theme.ui(11.5)).foregroundStyle(Theme.fg4)
                }
                if let sel = rec.option(chooser.plan.packID) {
                    VStack(alignment: .leading, spacing: 4) {
                        effect("Quality", sel.pack.changes.quality); effect("Speed", sel.pack.changes.speed); effect("Privacy", sel.pack.changes.privacy)
                    }
                }
                Button { chooser.advanced.toggle() } label: {
                    Text(chooser.advanced ? "Hide individual models" : "Choose individual models").font(Theme.ui(12, .medium)).foregroundStyle(Theme.fg3)
                }.buttonStyle(.plain)
                if chooser.advanced { advanced }
                ForEach(chooser.problems, id: \.self) { Text($0).font(Theme.ui(12)).foregroundStyle(Theme.fg2) }
            } else {
                Text("The model catalog could not be loaded, so the app will fetch models the way it did before.").font(Theme.ui(13)).foregroundStyle(Theme.fg2)
            }
            status
        }
    }

    private func effect(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(k).font(Theme.ui(12, .medium)).foregroundStyle(Theme.fg4).frame(width: 52, alignment: .leading)
            Text(v).font(Theme.ui(12)).foregroundStyle(Theme.fg2).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func packRow(_ o: PackOption, recommended: Bool) -> some View {
        let selected = o.pack.id == chooser.plan.packID
        let usable = o.available && (o.eligible || o.pack.tier == "cloud")
        return Button { if usable { chooser.choose(o.pack.id) } } label: {
            HStack(spacing: 10) {
                Circle().strokeBorder(selected ? Theme.fg1 : Theme.fg4, lineWidth: 1.5).background(Circle().fill(selected ? Theme.fg1 : .clear).padding(4)).frame(width: 16, height: 16)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(o.pack.name).font(Theme.ui(14, .medium)).foregroundStyle(Theme.fg1)
                        if recommended { Text("Recommended").font(Theme.ui(11)).foregroundStyle(Theme.fg3) }
                    }
                    Text(o.note ?? o.pack.summary).font(Theme.ui(11.5)).foregroundStyle(Theme.fg4).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text(o.available ? Self.size(o.sizeMb) : "").font(Theme.ui(12)).foregroundStyle(Theme.fg3)
            }
            .padding(.vertical, 10).opacity(usable ? 1 : 0.45)
        }
        .buttonStyle(.plain)
    }

    private var advanced: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(chooser.catalog?.pack(chooser.plan.packID)?.models.compactMap { chooser.catalog?.model($0) } ?? []) { m in
                let locked = ["wake", "vad"].contains(m.role)
                let on = !chooser.plan.disabled.contains(m.id)
                Button { chooser.toggle(m.id) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: on ? "checkmark.square.fill" : "square").font(.system(size: 13)).foregroundStyle(locked ? Theme.fg4 : Theme.fg2)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(m.name).font(Theme.ui(12.5)).foregroundStyle(Theme.fg1)
                            Text("\(m.license)\(m.voices.isEmpty ? "" : " | voices: " + m.voices.joined(separator: ", "))").font(Theme.ui(11)).foregroundStyle(Theme.fg4)
                        }
                        Spacer()
                        Text(m.sizeMb.map(Self.size) ?? "").font(Theme.ui(11.5)).foregroundStyle(Theme.fg3)
                    }
                }.buttonStyle(.plain).disabled(locked)
            }
        }
    }

    @ViewBuilder private var status: some View {
        switch chooser.phase {
        case .choosing: EmptyView()
        case .downloading(let f):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Downloading \(Self.size(chooser.pendingMB * (1 - f)))  left").font(Theme.ui(12)).foregroundStyle(Theme.fg3)
                    Spacer()
                    SetupTextButton(title: "Cancel") { chooser.cancel() }
                }
                GeometryReader { g in ZStack(alignment: .leading) { Capsule().fill(Theme.lineStrong); Capsule().fill(Theme.accent).frame(width: g.size.width * f) } }.frame(height: 3)
            }
        case .benchmarking: SetupStatusDot(text: "Checking speed", on: false)
        case .ready(let note): VStack(alignment: .leading, spacing: 4) { SetupStatusDot(text: "Models ready", on: true); if let n = note { Text(n).font(Theme.ui(12)).foregroundStyle(Theme.fg3) } }
        case .fellBack(let r): VStack(alignment: .leading, spacing: 4) { SetupStatusDot(text: "Switched to a lighter pack", on: true); Text(r).font(Theme.ui(12)).foregroundStyle(Theme.fg3) }
        case .failed(let m): Text(m).font(Theme.ui(12.5)).foregroundStyle(Theme.fg1)
        }
    }
}
