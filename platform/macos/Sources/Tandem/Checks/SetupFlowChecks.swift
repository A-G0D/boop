import CryptoKit
import Foundation

/// `Tandem --selftest setup`: step order and time budget, deep links, the Screen Recording state machine, progress persistence,
/// request routing and key handling. Everything runs on fakes: no system prompt, no Settings window, no Keychain write, no network.
/// The one live part reads status only (authorizationStatus-style calls), which cannot prompt.
enum SetupFlowChecks {
    static func runOnMainLoop(_ args: [String]) -> Never {
        Task { @MainActor in let ok = await run(); exit(ok ? 0 : 1) }
        RunLoop.main.run()
        exit(0)
    }

    @MainActor static func run() async -> Bool {
        var fails = 0, passes = 0
        func check(_ ok: Bool, _ what: String) { if ProcessInfo.processInfo.environment["SETUP_VERBOSE"] != nil { print("check", what); fflush(stdout) }; if ok { passes += 1 } else { fails += 1; print("FAIL " + what) } }
        func make(_ sys: FakePermissionSystem = FakePermissionSystem(), kv: MemoryKV = MemoryKV(), secrets: MemorySecret = MemorySecret(), resume: Bool = true)
            -> (SetupFlowModel, FakePermissionSystem, FakeRequester, MemoryKV, MemorySecret) {
            let req = FakeRequester()
            let m = SetupFlowModel(checker: PermissionsChecker(system: sys, kv: kv), requester: req, secrets: secrets, kv: kv, resume: resume, chooser: fakeChooser(kv: kv).0)
            m.autoAdvanceEnabled = false
            m.verifyKey = { _ in nil }
            return (m, sys, req, kv, secrets)
        }

        func ix(_ id: String) -> Int { SetupFlowCopy.steps.firstIndex { $0.id == id }! }
        // 1. order, required steps, budget
        let ids = SetupFlowCopy.steps.map(\.id)
        check(ids == ["welcome", "key", "mic", "models", "ax", "personal", "automation", "files", "finish", "screen", "test"], "step order: \(ids)")
        check(SetupFlowCopy.steps.filter { $0.required }.map(\.id) == ["welcome", "key", "mic", "models"], "only welcome, key, microphone and models are required")
        check(ids.last == "test" && ids[ids.count - 2] == "screen", "Screen Recording sits right before the test (relaunch costs least there)")
        check(SetupFlowCopy.budgetSeconds() <= 90, "full run budget \(SetupFlowCopy.budgetSeconds()) s is within 90 s")
        check(Set(ids).count == ids.count, "step ids unique")

        // 2. deep links
        var kinds: [PermissionKind] = SetupFlowCopy.steps.flatMap(\.rows)
        kinds.append(.fullDisk)
        for k in kinds where k != .apiKey {
            let u = SetupPane.url(for: k)?.absoluteString ?? ""
            check(u.hasPrefix("x-apple.systempreferences:"), "deep link for \(k.title)")
        }
        check(SetupPane.url(for: .screenRecording)?.absoluteString.hasSuffix("Privacy_ScreenCapture") == true, "screen recording pane")
        check(SetupPane.url(for: .fullDisk)?.absoluteString.hasSuffix("Privacy_AllFiles") == true, "full disk pane")
        check(SetupPane.url(for: .automation(.messages))?.absoluteString.hasSuffix("Privacy_Automation") == true, "automation pane")

        // 3. Screen Recording state machine (the relaunch / stale problem)
        do {
            let sys = FakePermissionSystem(); let kv = MemoryKV()
            let c = PermissionsChecker(system: sys, kv: kv)
            check(c.screenRecording() == .notDetermined, "SR: never asked")
            c.notePromptedScreenRecording()
            check(c.screenRecording() == .denied, "SR: asked, not granted")
            sys.srPreflight = true
            check(c.screenRecording() == .granted, "SR: granted")
            sys.srPreflight = false
            check(c.screenRecording() == .denied, "SR: revoked under the same signature")
            sys.sig = "bbbb"
            check(c.screenRecording() == .stale, "SR: signature changed after a rebuild is stale, not denied")
            sys.srPreflight = true
            check(c.screenRecording() == .granted, "SR: granted again records the new signature")
            sys.srPreflight = false
            check(c.screenRecording() == .denied, "SR: new signature now owns the history")
        }

        // 4. reads never request anything
        do {
            let (m, _, req, _, _) = make()
            m.refresh(); m.refresh(); m.goto(ix("automation")); m.refresh()
            check(req.log.isEmpty, "status reads trigger no request or Settings open: \(req.log)")
        }

        // 5. request routing
        do {
            let (m, sys, req, _, _) = make()
            m.goto(ix("mic"))
            await m.performAllow(.microphone)
            check(req.log == ["mic"], "undetermined mic: system prompt only, no Settings")
            req.log = []; sys.mic = .denied; m.refresh()
            await m.performAllow(.microphone)
            check(req.log == ["open:x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"], "denied mic: deep link only, no re-prompt: \(req.log)")
            req.log = []
            await m.performAllow(.contacts)
            check(req.log == ["contacts"], "contacts prompt only on press")
            req.log = []
            await m.performAllow(.accessibility)
            check(req.log.first == "ax-prompt" && req.log.count == 2, "accessibility: prompt then pane")
            req.log = []
            await m.performAllow(.screenRecording)
            check(req.log.first == "sr-prompt" && req.log.count == 2, "screen recording first press: prompt then pane")
            req.log = []; sys.sig = "zzzz"; m.refresh()
            await m.performAllow(.fullDisk)
            check(req.log.count == 1 && req.log[0].hasSuffix("Privacy_AllFiles"), "full disk: pane only")
            req.log = []
            await m.performAllow(.loginItem)
            check(req.log == ["login:true"], "login item registers")
        }

        // 6. persistence and resume
        do {
            let kv = MemoryKV()
            let (m1, _, _, _, _) = make(kv: kv)
            m1.goto(ix("personal"))
            let (m2, _, _, _, _) = make(kv: kv)
            check(m2.step.id == "personal", "a new launch resumes at the saved step")
            m2.finish()
            let (m3, _, _, _, _) = make(kv: kv)
            check(m3.step.id == "welcome" && !m3.progress.completed, "a finished setup starts clean if opened again")
        }

        // 7. skip rules and markers
        do {
            let (m, _, _, _, _) = make()
            m.goto(1); m.skip()
            check(m.step.id == "key", "required step cannot be skipped")
            m.goto(ix("ax")); m.skip()
            check(m.progress.skipped.contains("ax") && m.step.id == "personal", "optional step skips and advances")
            check(m.marker(ix("ax")) == .skipped && m.marker(ix("personal")) == .current, "markers")
        }

        // 8. satisfied logic and restart hint
        do {
            let sys = FakePermissionSystem(); sys.mic = .granted; sys.contactsState = .granted; sys.calendarState = .granted
            let (m, _, _, _, _) = make(sys)
            check(m.isSatisfied(SetupFlowCopy.steps[2]), "mic step satisfied when granted")
            check(!m.isSatisfied(SetupFlowCopy.steps[ix("personal")]), "personal step needs all three")
            sys.remindersState = .granted; m.refresh()
            check(m.isSatisfied(SetupFlowCopy.steps[ix("personal")]), "personal step satisfied")
            m.goto(ix("screen"))
            check(!m.restartHint, "no restart hint before Settings was opened")
            m.openPane(.screenRecording); m.refresh()
            check(m.restartHint, "returned from Settings and still not granted: offer restart")
            sys.srPreflight = true; m.refresh()
            check(!m.restartHint, "granted clears the hint")
        }

        // 9. key handling (fake secret store, no network)
        check(DeepSeekKey.clean("  sk-" + "0123456789abcdef0123456789abcdef \n") == "sk-" + "0123456789abcdef0123456789abcdef", "key trimmed")
        check(DeepSeekKey.clean("hello") == nil && DeepSeekKey.clean("sk-short") == nil && DeepSeekKey.clean("sk-aaaa bbbb cccc dddd eeee ffff") == nil, "bad keys rejected")
        do {
            let (m, _, _, _, secrets) = make()
            m.keyDraft = "nope"; m.saveKey()
            check(secrets.value == nil && m.keyMessage != nil, "invalid key is not stored")
            m.keyDraft = "sk-" + "0123456789abcdef0123456789abcdef"; m.saveKey()
            check(secrets.value != nil && m.keyDraft.isEmpty, "valid key stored and the draft cleared")
            check(m.state(.apiKey) == .notDetermined || m.state(.apiKey) == .granted, "key state readable")
        }

        // 10. models and wake test
        do {
            let ms = SetupModelStatus.shared
            ms.report("Loading voice detector"); let a = ms.fraction
            ms.report("Loading wake model"); let b = ms.fraction
            ms.report("Loading speech recognition"); let c = ms.fraction
            ms.report("Loading voice check"); let d = ms.fraction
            check(a < b && b < c && c < d && d < 1, "model progress rises by stage")
            ms.finish()
            check(ms.phase == .ready && ms.fraction == 1, "model ready")
            let (m, _, _, _, _) = make()
            check(!m.isSatisfied(SetupFlowCopy.steps[ix("test")]), "test not passed yet")
            m.heard()
            check(m.isSatisfied(SetupFlowCopy.steps[ix("test")]), "wake heard passes the test")
        }

        // 11. live status reads (cannot prompt): just must not crash and must return a value
        do {
            let live = LivePermissionSystem()
            _ = live.microphone(); _ = live.accessibility(); _ = live.screenPreflight(); _ = live.signature()
            _ = live.contacts(); _ = live.calendar(); _ = live.reminders(); _ = live.loginItem()
            check(true, "live status reads ran")
        }

        await modelChecks(check)

        print("setup checks: \(passes) passed, \(fails) failed")
        return fails == 0
    }

    // MARK: model chooser

    final class FakeFetcher: ModelFetcher {
        var files: [String: [RemoteFile]] = [:]          // repo -> files
        var content: [String: Data] = [:]                 // repo/path -> bytes
        var fetched: [String] = []                        // "repo/path@offset"
        var corruptOnce: Set<String> = []
        var failAfter: Int?                               // abort the next fetch after this many bytes (simulates a dropped connection)
        func listFiles(repo: String, revision: String?) async throws -> [RemoteFile] { files[repo] ?? [] }
        func fetch(repo: String, revision: String?, file: RemoteFile, to part: URL, offset: Int64, progress: @escaping (Int64) -> Void) async throws {
            fetched.append("\(repo)/\(file.path)@\(offset)")
            var data = content["\(repo)/\(file.path)"] ?? Data()
            if corruptOnce.remove("\(repo)/\(file.path)") != nil { data[0] ^= 0xFF }
            var slice = data.suffix(from: Int(offset))
            if let n = failAfter { failAfter = nil; slice = slice.prefix(n); try Self.append(slice, part); throw InstallError.network("dropped") }
            try Self.append(slice, part)
            progress(Int64(data.count))
        }
        static func append(_ d: Data, _ u: URL) throws {
            if !FileManager.default.fileExists(atPath: u.path) { FileManager.default.createFile(atPath: u.path, contents: nil) }
            let h = try FileHandle(forWritingTo: u); defer { try? h.close() }
            try h.seekToEnd(); try h.write(contentsOf: d)
        }
    }
    struct FakeDetector: HardwareDetector { var profile: HardwareProfile; func detect() -> HardwareProfile { profile } }
    struct FakeBench: ModelBenchmark { var result: BenchResult; func run(budgetSeconds: Double) async -> BenchResult { result } }

    static func tempStore() -> ModelStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tandem-setup-\(UUID().uuidString)")
        return ModelStore(swiftRoot: d.appendingPathComponent("swift"), otherRoot: d.appendingPathComponent("other"), manifest: d.appendingPathComponent("installed.json"))
    }

    @MainActor static func fakeChooser(hw: HardwareProfile = FakeHardware.mac(ramGB: 32), kv: SetupKV = MemoryKV(), fetcher: FakeFetcher = FakeFetcher(),
                                       bench: BenchResult = BenchResult(asrRTF: 0.1, ttsRTF: 0.3)) -> (ModelChooser, FakeFetcher, ModelStore) {
        let store = tempStore()
        return (ModelChooser(catalog: ModelCatalog.load(), detector: FakeDetector(profile: hw), store: store, fetcher: fetcher, benchmark: FakeBench(result: bench), kv: kv), fetcher, store)
    }

    @MainActor static func modelChecks(_ check: (Bool, String) -> Void) async {
        guard let cat = ModelCatalog.load() else { check(false, "model_catalog.json loads"); return }
        check(cat.schema == 1 && cat.models.count >= 10 && cat.packs.map(\.tier) == ["cloud", "lite", "standard", "full"], "catalog shape")
        check(cat.packs.allSatisfy { p in p.models.allSatisfy { cat.model($0) != nil } }, "every pack model exists in the catalog")
        check(cat.models.allSatisfy { !$0.license.isEmpty && !$0.backend.isEmpty && !$0.platforms.isEmpty }, "every model has licence, backend, platforms")
        check(cat.models.filter { $0.available }.allSatisfy { $0.sizeMb != nil && ($0.repo != nil || $0.dest == "none") }, "available models are sized and sourced")
        check(cat.model("kyutai-tts")?.voices.contains("alba") == true, "voices provided are listed")
        check(cat.models.filter { !$0.available }.allSatisfy { !$0.downloadable }, "planned models are not downloadable")

        // recommendation by hardware (fake profiles, no detection)
        func rec(_ hw: HardwareProfile) -> Recommendation { ModelRecommender.recommend(cat, hw) }
        let r32 = rec(FakeHardware.mac(ramGB: 32))
        check(r32.recommendedID == "standard" && r32.option("full")?.eligible == true, "32 GB Apple Silicon: Standard by default, Full offered: \(r32.recommendedID)")
        check(rec(FakeHardware.mac(ramGB: 16)).recommendedID == "standard" && rec(FakeHardware.mac(ramGB: 16)).option("full")?.eligible == false, "16 GB: Standard, Full not eligible")
        check(rec(FakeHardware.mac(ramGB: 8)).tight, "8 GB Mac: no comfortable pack (Lite and Cloud are not real yet), flagged tight")
        check(rec(FakeHardware.intelMac).option("standard")?.eligible == false, "Intel Mac: Standard not eligible")
        check(rec(FakeHardware.windowsRTX).option("full")?.eligible == true && rec(FakeHardware.windowsRTX).option("full")?.available == true ? false : true, "Windows: packs are not built for windows yet")
        check(rec(FakeHardware.windowsRTX).option("standard")?.note == "Not built for windows yet", "Windows note")
        check(rec(FakeHardware.mac(ramGB: 32, disk: 1)).tight, "no disk: nothing recommended comfortably")
        check(r32.option("standard")!.sizeMb > 1100 && r32.option("standard")!.sizeMb < 1130, "Standard size is the sum of its models")
        check(r32.option("lite")?.available == false && r32.option("cloud")?.available == false, "planned packs are unavailable")

        // plan: toggles and dependencies
        var plan = ModelPlan(packID: "full")
        check(plan.models(cat).count == 7, "full has 7 models")
        plan.disabled = ["kyutai-tts"]
        check(!plan.models(cat).contains { $0.id == "kyutai-voices" }, "turning off kyutai-tts removes its voice files")
        plan.disabled = ["kyutai-tts", "kokoro"]
        check(plan.problems(cat).contains("Pick a voice."), "no voice left is a problem")
        plan.disabled = ["asr"]
        check(plan.problems(cat).contains("Pick a speech recognition model."), "no ASR is a problem")

        // fallback chain
        let hw = FakeHardware.mac(ramGB: 32)
        check(ModelRecommender.lighter(than: "full", in: cat, hw: hw)?.id == "standard", "full falls back to standard")
        check(ModelRecommender.lighter(than: "standard", in: cat, hw: hw) == nil, "standard has nothing lighter that is real")
        check(BenchPolicy.decide(packID: "full", result: BenchResult(asrRTF: 0.1, ttsRTF: 1.4), catalog: cat, hw: hw) == .fallback(to: "standard", reason: "On this machine the voice ran at 1.40x real time. Switching to Standard."), "slow TTS: fall back")
        check(BenchPolicy.decide(packID: "full", result: BenchResult(asrRTF: 0.2, ttsRTF: 0.3), catalog: cat, hw: hw) == .keep, "fast: keep")
        check(BenchPolicy.decide(packID: "standard", result: BenchResult(asrRTF: 3, ttsRTF: nil), catalog: cat, hw: hw) == .keep, "slow but nothing lighter: keep")
        check(BenchPolicy.decide(packID: "full", result: BenchResult(), catalog: cat, hw: hw) == .notMeasured, "no hooks: not measured")

        // installer: consent, disk, resume, checksum, success (all on fakes in a temp folder)
        func tiny(_ id: String, repo: String) -> CatalogModel {
            CatalogModel(id: id, name: id, role: "asr", repo: repo, revision: nil, license: "mit", sizeMb: 1, sha256: nil, verify: "hf-lfs", backend: ["cpu"], platforms: ["macos"],
                         min: HWRequirement(), ramGb: 0, dest: "other", check: "w.bin", voices: [], available: true)
        }
        let payload = Data((0..<1_000_000).map { UInt8($0 % 251) })
        func sha(_ d: Data) -> String { SHA256Hex.hex(d) }
        do {
            let f = FakeFetcher(); f.files["a/b"] = [RemoteFile(path: "w.bin", size: Int64(payload.count), sha256: sha(payload))]; f.content["a/b/w.bin"] = payload
            let store = tempStore(); let inst = ModelInstaller(fetcher: f, store: store, freeDiskMB: { 10_000 })
            let m = tiny("t", repo: "a/b")
            do { try await inst.install([m], consent: nil) { _ in }; check(false, "no consent must throw") } catch { check((error as? InstallError) == .noConsent, "download without consent is refused") }
            check(f.fetched.isEmpty, "nothing fetched without consent")
            let tok = ConsentToken(approvedMB: 1, packID: "x")
            let small = ModelInstaller(fetcher: f, store: store, freeDiskMB: { 100 })
            do { try await small.install([m], consent: tok) { _ in }; check(false, "disk check must throw") } catch { check({ if case .notEnoughDisk = (error as? InstallError) ?? .noConsent { return true }; return false }(), "not enough disk is refused before any download") }
            check(f.fetched.isEmpty, "nothing fetched when disk is short")
            // dropped connection, then resume from the partial file
            f.failAfter = 400_000
            do { try await inst.install([m], consent: tok) { _ in }; check(false, "dropped connection throws") } catch { check(true, "dropped connection surfaces") }
            try? await inst.install([m], consent: tok) { _ in }
            check(f.fetched.last == "a/b/w.bin@400000", "resume continues at the partial offset: \(f.fetched.last ?? "-")")
            check(store.isInstalled(m) && ModelInstaller.size(store.dir(m).appendingPathComponent("w.bin")) == Int64(payload.count), "installed with the right size")
            check(store.records()["t"] != nil, "install recorded")
            // bad checksum once: retried from scratch, then succeeds
            let f2 = FakeFetcher(); f2.files["c/d"] = [RemoteFile(path: "w.bin", size: Int64(payload.count), sha256: sha(payload))]; f2.content["c/d/w.bin"] = payload; f2.corruptOnce = ["c/d/w.bin"]
            let i2 = ModelInstaller(fetcher: f2, store: tempStore(), freeDiskMB: { 10_000 })
            try? await i2.install([tiny("u", repo: "c/d")], consent: tok) { _ in }
            check(f2.fetched.count == 2 && i2.store.isInstalled(tiny("u", repo: "c/d")), "checksum mismatch re-downloads once")
            // checksum always bad
            let f3 = FakeFetcher(); f3.files["e/f"] = [RemoteFile(path: "w.bin", size: Int64(payload.count), sha256: String(repeating: "0", count: 64))]; f3.content["e/f/w.bin"] = payload
            let i3 = ModelInstaller(fetcher: f3, store: tempStore(), freeDiskMB: { 10_000 })
            do { try await i3.install([tiny("v", repo: "e/f")], consent: tok) { _ in }; check(false, "bad checksum throws") } catch { check({ if case .checksum = (error as? InstallError) ?? .noConsent { return true }; return false }(), "persistent bad checksum is an error") }
            check(!i3.store.isInstalled(tiny("v", repo: "e/f")), "bad file is not marked installed")
            // planned model is never downloadable
            let planned = cat.model("moonshine-tiny")!
            do { try await inst.install([planned], consent: ConsentToken(approvedMB: 1e6, packID: "lite")) { _ in }; check(false, "planned must throw") } catch { check(true, "planned model refused") }
        }

        // chooser: the only path to a download is approveAndDownload; nothing starts on its own
        do {
            let (ch, f, _) = fakeChooser()
            check(ch.phase == .choosing && ch.plan.packID == "standard" && f.fetched.isEmpty, "chooser starts at the recommendation and downloads nothing")
            ch.choose("lite")
            check(ch.plan.packID == "standard", "an unavailable pack cannot be chosen")
            ch.choose("full"); ch.toggle("kyutai-tts"); ch.toggle("kws")
            check(ch.plan.disabled == ["kyutai-tts"], "advanced toggle works, required models are locked")
            check(ch.pendingMB > 0 && ch.canDownload && !ch.isSettled, "pending size is known before consent and the step is unsettled")
            let kv = MemoryKV()
            let (c2, _, _) = fakeChooser(kv: kv); c2.choose("full")
            let (c3, _, _) = fakeChooser(kv: kv)
            check(c3.plan.packID == "full", "choice persists across runs")
        }
        do {
            let (ch, _, _) = fakeChooser(bench: BenchResult(asrRTF: 0.1, ttsRTF: 2.0)); ch.choose("full")
            await ch.runBenchmark()
            if case .fellBack = ch.phase, ch.plan.packID == "standard" { check(true, "slow benchmark switches the plan") } else { check(false, "slow benchmark switches the plan: \(ch.phase)") }
            let (ok, _, _) = fakeChooser(); await ok.runBenchmark()
            if case .ready = ok.phase { check(true, "fast benchmark keeps the plan") } else { check(false, "fast benchmark keeps the plan") }
        }
    }
}

enum SHA256Hex {
    static func hex(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
}
