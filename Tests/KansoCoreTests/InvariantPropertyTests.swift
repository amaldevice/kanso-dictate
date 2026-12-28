import AppKit
import Foundation
import KansoCore

// Invariants the code relies on but never stated. Each one marked
// "Counterexample found" was broken when this suite was written.

@MainActor
func coordinatorInvariants() async {
    for insertion in [true, false] {
        // Counterexamples found: setEngine during .transcribing stranded the
        // pipeline; superseded sessions pasted text that history never saw.
        await Properties.check("any schedule of start/stop/chunk/switch settles, pastes once, records what it pasted (insertion \(insertion))", cases: 80) { g in
            let harness = CoordinatorHarness(engine: TaggedLiveEngine("L"), liveInsertion: insertion)
            defer { harness.dispose() }
            let c = harness.coordinator
            var trace: [String] = []
            for _ in 0..<g.int(3...14) {
                switch g.int(0...7) {
                case 0, 1: c.startDictation(); trace.append("start")
                case 2: c.stopDictation(); trace.append("stop")
                case 3, 4: harness.recorder.push(); trace.append("chunk")
                case 5:
                    let id = g.pick(["L", "M", "B"])
                    c.setEngine(id == "B" ? TaggedBatchEngine(id) : TaggedLiveEngine(id))
                    trace.append("switch \(id) in \(c.state)")
                default: let ms = g.int(0...7); await uncancellableSleep(milliseconds: ms); trace.append("wait \(ms)")
                }
            }
            c.stopDictation()
            let log = trace.joined(separator: ", ")
            let settled = await eventually { harness.isSettled }
            try require(settled, "stuck in \(c.state) after: \(log)")
            let restored = await eventually(timeout: 1) { harness.clipboard == "ORIGINAL" }
            try require(restored, "clipboard left as [\(harness.clipboard ?? "nil")] after: \(log)")
            let words = harness.pasted.value.flatMap { $0.split(separator: " ").map(String.init) }
            try require(Set(words).count == words.count, "pasted twice \(words) after: \(log)")
            let saved = harness.history.records.map(\.text).joined(separator: " ")
            for word in words { try require(saved.contains(word), "pasted [\(word)] is missing from history after: \(log)") }
        }
    }

    // Counterexample found: the switch bumped the generation the finishing
    // task was waiting under, leaving the state at .transcribing for good.
    await Properties.check("switching engines while a live dictation is finishing still delivers it", cases: 10) { g in
        let engine = TaggedLiveEngine("L")
        engine.stopDelayMs = 10...20
        let harness = CoordinatorHarness(engine: engine, liveInsertion: g.bool())
        defer { harness.dispose() }
        harness.coordinator.startDictation()
        await uncancellableSleep(milliseconds: 3)
        harness.coordinator.stopDictation()
        harness.coordinator.setEngine(TaggedBatchEngine("B"))
        let settled = await eventually(timeout: 1) { harness.isSettled }
        try require(settled, "stuck in \(harness.coordinator.state)")
        try require(harness.coordinator.activeEngine.identifier == "B", "switch lost")
    }

    // Counterexample found: a switch re-armed the full cap from zero.
    await Properties.check("the recording cap bounds the whole recording, across engine switches", cases: 3) { g in
        let harness = CoordinatorHarness(engine: TaggedLiveEngine("L"), liveInsertion: false)
        defer { harness.dispose() }
        harness.coordinator.maxRecordingDuration = 0.6
        harness.coordinator.startDictation()
        await uncancellableSleep(milliseconds: g.int(350...500))
        harness.coordinator.setEngine(TaggedBatchEngine("B"))
        let stopped = await eventually(timeout: 0.45) { harness.coordinator.state != .recording }
        try require(stopped, "still recording well past the 0.6 s cap")
    }

    // Counterexample found: counting Characters loses text when a delta
    // starts with a combining mark or completes a CRLF.
    await Properties.check("live insertion pastes exactly the committed transcript for any Unicode deltas", cases: 60) { g in
        let engine = TaggedLiveEngine("U")
        let deltas = (0..<g.int(1...5)).map { _ in g.string(from: ["a", " ", "\u{301}", "\r", "\n", "👩", "\u{200D}", "か", "\u{3099}", "i"], length: 1...4) }
        engine.scriptedDeltas = deltas
        let harness = CoordinatorHarness(engine: engine, liveInsertion: true)
        defer { harness.dispose() }
        harness.coordinator.startDictation()
        for _ in deltas { harness.recorder.push() }
        harness.coordinator.stopDictation()
        let settled = await eventually { harness.isSettled }
        try require(settled, "stuck")
        let want = deltas.reduce("", DictationCoordinator.joinedTranscript)
        let got = harness.pasted.value.joined()
        try require(Array(got.unicodeScalars) == Array(want.unicodeScalars), "pasted \(got.debugDescription), committed \(want.debugDescription)")
    }

    // Counterexample found: every Settings keystroke dropped the loaded model.
    await Properties.check("saving unchanged WhisperKit settings keeps the loaded engine", cases: 5) { g in
        let suite = "prop.reuse.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("local", forKey: "stt_provider_mode")
        let harness = CoordinatorHarness(engine: TaggedBatchEngine("B"), liveInsertion: false)
        defer { harness.dispose() }
        harness.coordinator.configureEngineFromPreferences(defaults: defaults)
        let first = harness.coordinator.activeEngine as! WhisperKitEngine
        defaults.set("unrelated", forKey: "gemini_model")
        harness.coordinator.configureEngineFromPreferences(defaults: defaults)
        try require(harness.coordinator.activeEngine as? WhisperKitEngine === first, "engine rebuilt")
        defaults.set("openai_whisper-small", forKey: "whisperkit_model_variant")
        harness.coordinator.configureEngineFromPreferences(defaults: defaults)
        try require(harness.coordinator.activeEngine as? WhisperKitEngine !== first, "variant change ignored")
    }
}

@MainActor
func clipboardInvariants() async {
    // Counterexample found: a session begun inside a one-shot paste's restore
    // delay took the dictated text for the user's clipboard.
    await Properties.check("the clipboard always returns to the user's last copy", cases: 120) { g in
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        func userCopies(_ text: String) { pasteboard.clearContents(); pasteboard.setString(text, forType: .string) }
        userCopies("user0")
        var expected = "user0", trace: [String] = []
        let injector = TextInjector(restoreDelayMs: 4, pasteboard: pasteboard, frontmostPIDProvider: { 1 }, pasteKeystroke: {})
        var session: LiveTextInjectorSession?
        for i in 1...g.int(2...10) {
            switch g.int(0...6) {
            case 0, 1: session?.finishImmediately(); session = nil; try await injector.inject(text: "dictated\(i)"); trace.append("inject")
            case 2: session?.finishImmediately(); session = injector.beginLiveSession(); trace.append("begin")
            case 3, 4: if let session { trace.append("append \(try session.append("delta\(i)"))") }
            case 5: expected = "user\(i)"; userCopies(expected); trace.append("copy")
            default: await uncancellableSleep(milliseconds: g.int(0...6)); trace.append("wait")
            }
        }
        await session?.finishAndWait()
        let want = expected
        let ok = await eventually(timeout: 0.5) { pasteboard.string(forType: .string) == want }
        try require(ok, "clipboard is [\(pasteboard.string(forType: .string) ?? "nil")], user had [\(want)] after: \(trace.joined(separator: ", "))")
    }

    // Counterexample found: the failure path skipped the restore.
    await Properties.check("a failed paste keystroke still restores the clipboard", cases: 10) { g in
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("user", forType: .string)
        let injector = TextInjector(restoreDelayMs: 1, pasteboard: pasteboard, frontmostPIDProvider: { 1 },
                                    pasteKeystroke: { throw TextInjectorError.eventCreationFailed })
        if g.bool() {
            do { try await injector.inject(text: "dictated"); throw PropertyFailure("no error") } catch is TextInjectorError {}
        } else {
            let session = injector.beginLiveSession()
            do { _ = try session.append("dictated"); throw PropertyFailure("no error") } catch is TextInjectorError {}
            await session.finishAndWait()
        }
        let ok = await eventually(timeout: 0.3) { pasteboard.string(forType: .string) == "user" }
        try require(ok, "clipboard left as [\(pasteboard.string(forType: .string) ?? "nil")]")
    }
}

@MainActor
func bridgeInvariants() async {
    // Counterexample found: with a 3 s stop timeout and a 1.5 s settle window,
    // any terminal event later than 1.5 s after release was reported as a timeout.
    await Properties.check("a terminal event inside the stop timeout always completes the drain", cases: 15) { g in
        let delay = UInt64(g.int(0...160)) * 1_000_000
        let transport = ScriptedTransport(onSend: { message, transport in
            guard message == .string("close") else { return }
            Task {
                try? await Task.sleep(nanoseconds: delay)
                transport.deliver(.string("f:tail"))
                transport.deliver(.string("done"))
            }
        })
        let session = PushEventLiveSession(transport: transport, config: scriptedBridgeConfig(stopTimeout: 0.3, settle: 0.2))
        _ = try await session.process(chunk: [0.1])
        let step = try await session.stop()
        try require(step.committedDelta == "tail", "got [\(step.committedDelta)]")
    }

    // Counterexample found: errors were built with String(describing:), which
    // prints the failing URL, and Gemini/Rev.ai/ElevenLabs put keys in it.
    await Properties.check("transport failures never expose the request URL, and connect() never hangs", cases: 3) { _ in
        let request = URLRequest(url: URL(string: "ws://127.0.0.1:1/live?key=SECRET")!)
        let transport = URLSessionWebSocketTransport(request: request)
        defer { transport.cancel() }
        do { _ = try await transport.receive(); throw PropertyFailure("connected to a closed port") } catch let error as STTError {
            try require(!"\(error) \(error.localizedDescription)".contains("SECRET"), "leaked: \(error)")
        }
        let failed = LockedBox(false)
        Task { do { try await transport.connect() } catch { failed.withLock { $0 = true } } }
        let ended = await eventually(timeout: 1) { failed.value }
        try require(ended, "connect() still suspended after the connection failed")
    }
}

@MainActor
func pureInvariants() async {
    // Counterexample found: `say "hi"` became `say"hi"`.
    await Properties.check("polish keeps every non-space character, never joins words, and is idempotent", cases: 2_000) { g in
        let words = ["hello", "i", "\"quoted\"", "'tis", "i'm", "5", "%", ".", ",", "(x)", "Éa", "日本", "ok?"]
        let text = (0..<g.int(0...8)).map { _ in g.pick(words) + g.pick([" ", "  ", "\t", "\n", " \n "]) }.joined()
        let once = TranscriptPolish.polish(text)
        try require(TranscriptPolish.polish(once) == once, "not idempotent: \(text.debugDescription) → \(once.debugDescription)")
        let strip = { (s: String) in s.filter { !$0.isWhitespace }.lowercased() }
        try require(strip(once) == strip(text), "changed content: \(text.debugDescription) → \(once.debugDescription)")
        let isWord = { (s: Substring) in s.contains { $0.isLetter } }
        try require(once.split(whereSeparator: \.isWhitespace).filter(isWord).count == text.split(whereSeparator: \.isWhitespace).filter(isWord).count,
                    "joined words: \(text.debugDescription) → \(once.debugDescription)")
    }

    // Counterexample found: NaN encoded as full scale in WAV, silence in PCM16.
    await Properties.check("WAV payload equals the PCM16 stream for every Float, including NaN and infinities", cases: 500) { g in
        let samples = (0..<g.int(0...20)).map { _ in
            g.pick([Float.nan, .infinity, -.infinity, 0, -0.0, 1, -1, 1.5, Float(bitPattern: UInt32.random(in: 0...UInt32.max, using: &g))])
        }
        let wav = WAVWriter.createWAVData(from: samples)
        try require(wav.dropFirst(44) == PCM16Converter.pcm16Data(from: samples), "\(samples)")
        if !samples.isEmpty {
            let decoded = try AudioDataParser.extractFloatSamples(from: wav)
            for (a, b) in zip(samples, decoded) where !a.isNaN {
                try require(abs(max(-1, min(1, a)) - b) < 0.0001, "\(a) decoded as \(b)")
            }
        }
    }

    await Properties.check("joinedTranscript only ever appends") { g in
        let alphabet = ["a", " ", "\n", "é", "\u{301}"]
        let a = g.string(from: alphabet, length: 0...6), b = g.string(from: alphabet, length: 0...6)
        let joined = Array(DictationCoordinator.joinedTranscript(a, b).unicodeScalars)
        try require(joined.starts(with: a.unicodeScalars) && joined.suffix(b.unicodeScalars.count).elementsEqual(b.unicodeScalars), "\(a.debugDescription) + \(b.debugDescription)")
        try require(joined.count - a.unicodeScalars.count - b.unicodeScalars.count <= 1, "more than one separator")
    }

    // Counterexample found: writes raced outside the lock.
    await Properties.check("history on disk matches memory after concurrent writes", cases: 15) { g in
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("prop-hist-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = HistoryStore(fileURL: url)
        DispatchQueue.concurrentPerform(iterations: g.int(2...24)) { i in
            store.addRecord(HistoryRecord(text: "\(i)", durationSeconds: 0, engineIdentifier: "e", timestamp: Date(timeIntervalSince1970: 0)))
        }
        try require(HistoryStore(fileURL: url).records == store.records, "disk lost records")
    }

    // Counterexample found: the next dictation overwrote an unreadable file.
    await Properties.check("an unreadable history file is kept, not overwritten", cases: 10) { g in
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prop-corrupt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let damaged = Data("[{\"text\":\"precious\(g.int(0...99))\"".utf8)
        try damaged.write(to: url)
        HistoryStore(fileURL: url).addRecord(HistoryRecord(text: "new", durationSeconds: 0, engineIdentifier: "e"))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        try require(files.contains { (try? Data(contentsOf: $0)) == damaged }, "damaged history was destroyed")
        try require(HistoryStore(fileURL: url).records.map(\.text) == ["new"], "new record missing")
    }

    // The same loss when the file cannot even be read, e.g. wrong permissions.
    await Properties.check("a history file without read permission is kept, not overwritten", cases: 5) { g in
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prop-denied-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        HistoryStore(fileURL: url).addRecord(HistoryRecord(text: "precious\(g.int(0...99))", durationSeconds: 0, engineIdentifier: "e"))
        let original = try Data(contentsOf: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        HistoryStore(fileURL: url).addRecord(HistoryRecord(text: "new", durationSeconds: 0, engineIdentifier: "e"))
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for file in files {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        try require(files.contains { (try? Data(contentsOf: $0)) == original }, "unreadable history was destroyed")
        try require(HistoryStore(fileURL: url).records.map(\.text) == ["new"], "new record missing")
    }

    // Counterexample found: re-enabling never re-read the keyboard, so a
    // release missed during the outage left the microphone recording.
    await Properties.check("a trigger released while the tap was disabled is noticed on re-enable", cases: 20) { g in
        let flags = LockedBox<UInt64>(0)
        let trigger = g.pick(PTTTriggerKey.allCases)
        let left = trigger == .leftOption
        let manager = EventTapManager(trigger: trigger, environment: inertTapEnvironment(flags: flags))
        let ups = LockedBox(0)
        manager.onKeyUp = { ups.withLock { $0 += 1 } }
        manager.start()
        let down = EventTapManager.Constants.alternateMask
            | (left ? EventTapManager.Constants.leftOptionMask : EventTapManager.Constants.rightOptionMask)
        flags.withLock { $0 = down }
        manager.processFlagsChanged(keyCode: left ? 0x3A : 0x3D, flags: down)
        let releasedDuringOutage = g.bool()
        if releasedDuringOutage { flags.withLock { $0 = 0 } }
        manager.processTapDisabled()
        try require(ups.value == (releasedDuringOutage ? 1 : 0), "released \(releasedDuringOutage), key-ups \(ups.value)")
        manager.stop()
    }
}
