import AppKit
import Foundation
import KansoCore

/// Every bug fixed so far that has a runtime symptom, generalized from the
/// single failing case to a property over generated inputs. The issue or
/// commit each property guards is named in its title.
@MainActor
let propertyGroups: [(name: String, run: @MainActor () async -> Void)] = [
    ("bridge", { await liveBridgeRegressions(); await bridgeInvariants() }),
    ("providers", providerRegressions),
    ("coordinator", coordinatorInvariants),
    ("actors", coordinatorAndActorRegressions),
    ("hotkey", hotkeyRegressions),
    ("storage", storageAndSettingsRegressions),
    ("clipboard", clipboardInvariants),
    ("pure", pureInvariants),
]

@MainActor
func runPropertyTests(groups: [String]) async {
    for name in groups {
        guard let group = propertyGroups.first(where: { $0.name == name }) else {
            print("Unknown property group \(name); have \(propertyGroups.map(\.name).joined(separator: ", "))")
            exit(2)
        }
        await group.run()
    }
}

// MARK: - Live bridge (#55, #57, #72, #73, #74, #76)

@MainActor
private func liveBridgeRegressions() async {
    await Properties.check("#72 audio flows iff open + setup ack arrive before one combined deadline", cases: 25) { g in
        let timeout = 10.0
        let openAt = Double(g.int(0...14)), ackAt = openAt + Double(g.int(0...8))
        let now = LockedBox(0.0)
        let transport = ScriptedTransport(opened: false)
        let session = PushEventLiveSession(
            transport: transport,
            config: scriptedBridgeConfig(setupTimeout: timeout, requiresSetup: true, clock: { now.value })
        )
        let finished = LockedBox(false)
        let work = Task { () -> Bool in
            defer { finished.withLock { $0 = true } }
            do { _ = try await session.process(chunk: [0.1]); return true } catch { return false }
        }
        for t in 0...24 where !finished.value {
            now.withLock { $0 = Double(t) }
            // Let the bridge observe this instant before the peer acts in it.
            try await Task.sleep(nanoseconds: 7_000_000)
            if Double(t) == openAt { transport.open() }
            if Double(t) == ackAt { transport.deliver(.string("ack")) }
            if Double(t) == ackAt, ackAt <= timeout {
                _ = await eventually { finished.value }
            }
        }
        let ended = await eventually { finished.value }
        try require(ended, "process() hung (open \(openAt), ack \(ackAt))")
        let ok = await work.value
        try require(ok == (ackAt <= timeout), "open \(openAt), ack \(ackAt): sent=\(ok)")
        if !ok { try require(transport.sentAudioFrames == 0, "audio leaked before the ack") }
        _ = try? await session.stop()
    }

    await Properties.check("#73 an abnormal close during the drain always fails stop(), wherever it lands", cases: 40) { g in
        let events = (0..<g.int(0...4)).map { "f:w\($0)" } + (g.bool() ? ["done"] : [])
        let transport = ScriptedTransport(onSend: { message, transport in
            guard message == .string("close") else { return }
            events.forEach { transport.deliver(.string($0)) }
            transport.close(WebSocketAbnormalCloseError(closeCode: 1006))
        })
        let session = PushEventLiveSession(transport: transport, config: scriptedBridgeConfig(settle: 0.2))
        _ = try await session.process(chunk: [0.1])
        do {
            let step = try await session.stop()
            throw PropertyFailure("returned [\(step.committedDelta)] as complete after \(events) + 1006")
        } catch is STTError {}
    }

    await Properties.check("#76 trailing finals spaced under the settle window are all kept, in order", cases: 12) { g in
        let settle = 1.5
        let now = LockedBox(100.0)
        let transport = ScriptedTransport()
        let session = PushEventLiveSession(
            transport: transport, config: scriptedBridgeConfig(settle: settle, clock: { now.value })
        )
        _ = try await session.process(chunk: [0.1])
        let result = Task { try await session.stop() }
        _ = await eventually { transport.sent.contains(.string("close")) }
        transport.deliver(.string("f:w0"))
        transport.deliver(.string("done"))
        var expected = "w0"
        try await Task.sleep(nanoseconds: 15_000_000)
        for i in 1...g.int(1...5) {
            now.withLock { $0 += Double(g.int(1...14)) / 10 }
            transport.deliver(.string("f:w\(i)"))
            expected += " w\(i)"
            let want = expected
            let seen = await eventually { await session.peekStep().committedDelta == want }
            try require(seen, "final w\(i) dropped")
        }
        now.withLock { $0 += settle + 0.1 }
        let step = try await result.value
        try require(step.committedDelta == expected, "got [\(step.committedDelta)], want [\(expected)]")
    }

    await Properties.check("#74 EndOfStream.last_seq_no equals the audio frames sent", cases: 40) { g in
        let openLate = g.bool()
        let transport = ScriptedTransport(opened: !openLate, onSend: { message, transport in
            if case .string(let text) = message, text.contains("EndOfStream") {
                transport.deliver(.string(#"{"message":"EndOfTranscript"}"#))
            }
        })
        let engine = SpeechmaticsSTTEngine(
            config: SpeechmaticsSTTConfig(apiKey: "k"), transportFactory: ScriptedTransportFactory(transport: transport)
        )
        let session = try await engine.makeLiveStreamSession(language: nil)
        if openLate { Task { try? await Task.sleep(nanoseconds: 3_000_000); transport.open() } }
        for _ in 0..<g.int(1...4) {
            _ = try await session.process(chunk: Array(repeating: 0.1, count: g.int(1...40_000)))
        }
        _ = try await session.stop()
        guard case .string(let last)? = transport.sent.last,
              let json = try JSONSerialization.jsonObject(with: Data(last.utf8)) as? [String: Any],
              let seq = json["last_seq_no"] as? Int else { throw PropertyFailure("no EndOfStream sent") }
        try require(seq == transport.sentAudioFrames, "last_seq_no \(seq), frames \(transport.sentAudioFrames)")
    }

    await Properties.check("#55 paced audio never runs more than 1 s ahead of the clock", cases: 60) { g in
        let now = LockedBox(0.0), sentSeconds = LockedBox(0.0), worstLead = LockedBox(0.0)
        let transport = ScriptedTransport(onSend: { message, _ in
            guard case .data(let audio) = message else { return }
            let total = sentSeconds.withLock { $0 += Double(audio.count / 2) / 16_000; return $0 }
            let time = now.value
            worstLead.withLock { $0 = max($0, total - time) }
        })
        let session = PushEventLiveSession(transport: transport, config: scriptedBridgeConfig(
            pace: true, frameSize: g.int(1_000...16_000), clock: { now.value },
            sleeper: { delay in now.withLock { $0 += delay } }
        ))
        try await session.waitUntilOpen()
        for _ in 0..<g.int(1...4) {
            _ = try await session.process(chunk: Array(repeating: 0, count: g.int(1...48_000)))
        }
        try require(worstLead.value <= 1.000_001, "ran \(worstLead.value) s ahead")
        transport.deliver(.string("done"))
        _ = try await session.stop()
    }

    await Properties.check("#57 mid-session Mistral dones never end the drain before the final done", cases: 15) { g in
        let segments = g.int(1...4)
        let transport = ScriptedTransport(onSend: { message, transport in
            guard case .string(let text) = message, text.contains("input_audio.end") || text.contains("input_audio_end") else { return }
            Task {
                try? await Task.sleep(nanoseconds: 15_000_000)
                transport.deliver(.string(#"{"type":"transcription.done","text":"tail"}"#))
            }
        })
        let engine = MistralRealtimeSTTEngine(
            config: STTRemotePreset.voxtral.makeConfig(apiKey: "k"),
            realtimeModel: MistralRealtimeSTTEngine.defaultRealtimeModel,
            transportFactory: ScriptedTransportFactory(transport: transport)
        )
        let session = try await engine.makeLiveStreamSession(language: nil)
        var text = ""
        for i in 0..<segments {
            transport.deliver(.string("{\"type\":\"transcription.done\",\"text\":\"s\(i)\"}"))
            let bridge = session as! PushEventLiveSession
            let seen = await eventually { await !bridge.peekStep().committedDelta.isEmpty }
            try require(seen, "segment \(i) never committed")
            text = DictationCoordinator.joinedTranscript(text, try await session.process(chunk: [0.1]).committedDelta)
        }
        text = DictationCoordinator.joinedTranscript(text, try await session.stop().committedDelta)
        let want = ((0..<segments).map { "s\($0)" } + ["tail"]).joined(separator: " ")
        try require(text == want, "got [\(text)], want [\(want)]")
    }
}

// MARK: - Provider requests (#20-#24, #27, #74, #75, PR reviews)

@MainActor
private func providerRegressions() async {
    let padding = ["", " ", "\n", "\t ", " \n "]

    await Properties.check("#74 Speechmatics language: supplied wins, default only for enhanced, else omitted") { g in
        let model = g.pick(["enhanced", "Enhanced", "standard", "melia-1"])
        let language = g.pick([nil, "", "  ", "id", " de "])
        let engine = SpeechmaticsSTTEngine(config: SpeechmaticsSTTConfig(apiKey: "k", model: g.pick(padding) + model))
        let json = try JSONSerialization.jsonObject(with: Data(engine.buildStartRecognitionMessage(language: language).utf8)) as! [String: Any]
        let sent = (json["transcription_config"] as! [String: Any])["language"] as? String
        let supplied = language?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let want = !supplied.isEmpty ? supplied : (model.lowercased() == "enhanced" ? "en" : nil)
        try require(sent == want, "model \(model), language \(language ?? "nil"): sent \(sent ?? "nil")")
    }

    await Properties.check("#75 the OpenAI batch request never pairs verbose_json with a model that rejects it") { g in
        let model = g.pick(OpenAIRealtimeTranscription.realtimeCapableModels)
        let engine = OpenAIRealtimeSTTEngine(config: OpenAICompatibleConfig(
            baseURL: URL(string: "https://api.openai.com/v1")!, apiKey: "k", model: model
        ))
        let batch = engine.batchEngine.config.model
        try require(!OpenAIRealtimeTranscription.modelsWithoutVerboseJSON.contains(batch), "\(model) batches as \(batch)")
        try require(engine.liveModel == model, "live model rewritten to \(engine.liveModel)")
        // Foreign models that merely contain "transcribe" keep verbose_json.
        let foreign = g.pick(["voxtral-", "acme-", "whisper-"]) + g.pick(["transcribe", "mini-transcribe-1"])
        try require(OpenAICompatibleSTTEngine.responseFormat(for: foreign) == "verbose_json", foreign)
    }

    await Properties.check("b397c52 pasted credentials are trimmed for every provider") { g in
        let suite = "prop.trim.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let secrets = InMemorySecretStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let pad = { (g: inout SeededGenerator, s: String) in g.pick(padding) + s + g.pick(padding) }
        let audio = Data([1, 2])
        let mode = g.pick(STTProviderMode.allCases.filter { $0 != .local && $0 != .whistle && $0 != .peel && $0 != .tinyasr })
        defaults.set(mode.rawValue, forKey: "stt_provider_mode")
        for key in ["stt_api_key", "gemini_api_key", "deepgram_api_key", "cloudflare_api_token", "assemblyai_api_key",
                    "speechmatics_api_key", "revai_api_key", "elevenlabs_api_key"] {
            try! secrets.write(pad(&g, "KEY"), account: key)
        }
        defaults.set(pad(&g, "ACCT"), forKey: "cloudflare_account_id")
        let request: URLRequest, header: String, want: String
        switch DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: secrets) {
        case let e as OpenAICompatibleSTTEngine:
            (request, header, want) = (try e.buildRequest(audioData: audio, language: nil, prompt: nil), "Authorization", "Bearer KEY")
        case let e as GeminiSTTEngine:
            (request, header, want) = (try e.buildRequest(audioData: audio, language: nil, prompt: nil), "x-goog-api-key", "KEY")
        case let e as DeepgramSTTEngine:
            (request, header, want) = (try e.buildRequest(audioData: audio, language: nil, prompt: nil), "Authorization", "Token KEY")
        case let e as CloudflareSTTEngine:
            (request, header, want) = (try e.buildRequest(audioData: audio, language: nil, prompt: nil), "Authorization", "Bearer KEY")
        case let e as AssemblyAISTTEngine: // raw key: a Bearer prefix was the original bug
            (request, header, want) = (try e.buildUploadRequest(audioData: audio), "Authorization", "KEY")
        case let e as SpeechmaticsSTTEngine:
            (request, header, want) = (try e.buildCreateRequest(audioData: audio, language: nil, prompt: nil), "Authorization", "Bearer KEY")
        case let e as RevAISTTEngine:
            (request, header, want) = (try e.buildLiveRequest(language: nil), "Authorization", "Bearer KEY")
        case let e as ElevenLabsSTTEngine:
            (request, header, want) = (try e.buildRequest(audioData: audio, language: nil), "xi-api-key", "KEY")
        default: throw PropertyFailure("unexpected engine for \(mode)")
        }
        let sent = request.value(forHTTPHeaderField: header)
        try require(sent == want, "\(mode): \(header) = [\(sent ?? "nil")]")
    }

    await Properties.check("f7a7a07 arbitrary model and account text never crashes URL building") { g in
        let junk = g.string(from: ["a", "/", " ", "%", "é", "?", "#", "[", "\\", "日", ":", "\u{0}"], length: 0...12)
        _ = try? GeminiSTTEngine(config: GeminiSTTConfig(apiKey: "k", model: junk)).buildRequest(audioData: Data([1]), language: nil, prompt: nil)
        _ = try? CloudflareSTTEngine(config: CloudflareSTTConfig(accountID: junk, apiToken: "t")).buildRequest(audioData: Data([1]), language: nil, prompt: nil)
        _ = try? CloudflareSTTEngine(config: CloudflareSTTConfig(accountID: junk, apiToken: "t")).buildLiveRequest(language: junk)
        _ = try? DeepgramSTTEngine(config: DeepgramSTTConfig(apiKey: "k", model: junk)).buildLiveRequest(language: junk)
    }

    await Properties.check("#39 every batch job ends in exactly one terminal state, after at most maxPollAttempts") { g in
        let maxAttempts = g.int(0...5), readyAt = g.int(1...7), failAt = g.pick([nil, g.int(1...7)])
        let log = LockedBox<[BatchJobState]>([]), polls = LockedBox(0)
        let result: String? = try? await BatchJobPoller.run(
            pollInterval: 0, maxPollAttempts: maxAttempts,
            onStateChange: { state in log.withLock { $0.append(state) } },
            submit: { "job" },
            poll: { _ in
                let n = polls.withLock { $0 += 1; return $0 }
                if n == failAt { throw STTError.networkError("x") }
                return n >= readyAt ? .ready("ok") : .pending
            },
            fetch: { _, payload in payload },
            timeoutError: { _ in .networkError("timeout") }
        )
        let states = log.value
        let terminal = states.filter { [.completed, .failed, .timedOut].contains($0) }
        try require(terminal.count == 1 && states.last == terminal.first, "states \(states)")
        try require(polls.value <= maxAttempts, "\(polls.value) polls > \(maxAttempts)")
        try require((result != nil) == (terminal.first == .completed), "result \(result ?? "nil"), \(states)")
    }
}

// MARK: - Coordinator, recorder, and model actors (#35, #36, 2708f1d, e94cb33)

@MainActor
private func coordinatorAndActorRegressions() async {
    await Properties.check("#36 a superseded batch dictation never lands after a newer one", cases: 40) { g in
        let harness = CoordinatorHarness(engine: TaggedBatchEngine("A"), liveInsertion: false)
        defer { harness.dispose() }
        for _ in 0..<g.int(2...6) {
            harness.coordinator.startDictation()
            harness.coordinator.stopDictation()
            if g.bool() { await uncancellableSleep(milliseconds: g.int(0...8)) }
        }
        let last = harness.recorder.session
        let settled = await eventually { harness.isSettled }
        try require(settled, "stuck in \(harness.coordinator.state)")
        await uncancellableSleep(milliseconds: 10)
        try require(harness.coordinator.lastTranscribedText == "Batch\(last)", "last text \(harness.coordinator.lastTranscribedText), session \(last)")
        let order = harness.history.records.reversed().compactMap { Int($0.text.dropFirst(5)) }
        try require(order == order.sorted() && Set(order).count == order.count, "history order \(order)")
    }

    await Properties.check("2708f1d live chunks concatenate to exactly the recorded samples", cases: 60) { g in
        let capture = PushedCaptureEngine()
        let recorder = AudioRecorder(engine: capture)
        for _ in 0..<g.int(1...3) {
            let stream = recorder.makeChunkStream(chunkSize: g.int(1...700))
            let consumer = Task { () -> [Float] in
                var all: [Float] = []
                for await chunk in stream { all += chunk }
                return all
            }
            try recorder.startRecording()
            for _ in 0..<g.int(0...8) {
                capture.push((0..<g.int(1...900)).map { _ in Float(g.int(-100...100)) / 100 })
            }
            let recording = try recorder.stopRecording()
            let streamed = await consumer.value
            try require(streamed == recording.samples, "streamed \(streamed.count), recorded \(recording.samples.count)")
        }
    }

    // The old consumer is cancelled on another thread while the new stream is
    // installed: only that overlap lets a stale onTermination arrive late.
    await Properties.check("2708f1d a late termination of an old chunk stream never detaches the new one", cases: 4_000) { g in
        let capture = PushedCaptureEngine()
        let recorder = AudioRecorder(engine: capture)
        let old = recorder.makeChunkStream(chunkSize: 10)
        let consumer = Task.detached { for await _ in old {} }
        if g.bool() { await Task.yield() }
        let current = LockedBox<AsyncStream<[Float]>?>(nil)
        DispatchQueue.concurrentPerform(iterations: 2) { i in
            if i == 0 { consumer.cancel() } else { current.withLock { $0 = recorder.makeChunkStream(chunkSize: 10) } }
        }
        await consumer.value
        try recorder.startRecording()
        capture.push(Array(repeating: 0.1, count: 25))
        _ = try recorder.stopRecording()
        // Buffered until read; a detached stream would never finish, so
        // bound the read by cancelling it.
        let stream = current.value!
        let received = LockedBox(0)
        let reader = Task.detached { for await chunk in stream { received.withLock { $0 += chunk.count } } }
        let complete = await eventually(timeout: 1) { received.value == 25 }
        reader.cancel()
        try require(complete, "new stream received \(received.value) of 25 samples")
    }

    await Properties.check("#35 concurrent initialize calls load the model once", cases: 25) { g in
        let loads = LockedBox(0)
        let actor = WhistleTranscriptionActor { _ in
            loads.withLock { $0 += 1 }
            await uncancellableSleep(milliseconds: 1)
            return ExclusiveAccessRuntime()
        }
        let callers = g.int(2...12)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<callers { group.addTask { try? await actor.initialize(config: WhistleConfig()) } }
        }
        try require(loads.value == 1, "\(loads.value) loads for \(callers) callers")
    }

    await Properties.check("e94cb33 native Whistle calls never overlap (unload, process, stop, transcribe)", cases: 40) { g in
        let runtime = ExclusiveAccessRuntime()
        let actor = WhistleTranscriptionActor { _ in runtime }
        try await actor.initialize(config: WhistleConfig())
        let ops = (0..<g.int(2...8)).map { _ in g.int(0...3) }
        await withTaskGroup(of: Void.self) { group in
            for op in ops {
                group.addTask {
                    switch op {
                    case 0: _ = try? await actor.transcribe(audioSamples: [0.1], language: nil, keywords: [])
                    case 1, 2:
                        guard let session = try? await actor.makeStreamSession(language: nil, keywords: []) else { return }
                        _ = try? await session.process(chunk: [0.1])
                        _ = try? await session.stop()
                    default: await actor.unload()
                    }
                }
            }
        }
        try require(runtime.maxConcurrent.value <= 1, "\(runtime.maxConcurrent.value) native calls ran at once for ops \(ops)")
        // Found by the WhistleActor TLA+ model: a stream still being created
        // when unload() ran was stopped after the models were gone.
        try require(runtime.callsAfterUnload.value == 0, "native call after unloadModels() for ops \(ops)")
    }

    await Properties.check("Whistle variant switches never overlap native calls or leak a runtime", cases: 40) { g in
        let active = LockedBox(0)
        let maxConcurrent = LockedBox(0)
        let runtimes = LockedBox<[ExclusiveAccessRuntime]>([])
        let actor = WhistleTranscriptionActor { _ in
            let runtime = ExclusiveAccessRuntime(active: active, maxConcurrent: maxConcurrent)
            await runtime.native()
            runtimes.withLock { $0.append(runtime) }
            return runtime
        }
        let ops = (0..<g.int(2...8)).map { _ in (kind: g.int(0...4), variant: g.pick(WhistleModelVariant.allCases)) }
        await withTaskGroup(of: Void.self) { group in
            for op in ops {
                let config = WhistleConfig(variant: op.variant)
                group.addTask {
                    switch op.kind {
                    case 0, 1: _ = try? await actor.transcribe(audioSamples: [0.1], language: nil, keywords: [], config: config)
                    case 2, 3:
                        guard let session = try? await actor.makeStreamSession(language: nil, keywords: [], config: config) else { return }
                        _ = try? await session.process(chunk: [0.1])
                        _ = try? await session.stop()
                    default: await actor.unload()
                    }
                }
            }
        }
        await actor.unload()
        let trace = ops.map { "\($0.kind):\($0.variant.id)" }
        try require(maxConcurrent.value <= 1, "\(maxConcurrent.value) native calls ran at once for ops \(trace)")
        try require(runtimes.value.allSatisfy { $0.callsAfterUnload.value == 0 }, "native call after unloadModels() for ops \(trace)")
        // Callers wanting different variants once reloaded each other's model
        // thousands of times. An unload() may cost its victim one more load.
        try require(runtimes.value.count <= 2 * ops.count, "\(runtimes.value.count) loads for ops \(trace)")
        try require(runtimes.value.allSatisfy(\.isUnloaded), "a replaced runtime was never unloaded for ops \(trace)")
    }
}

/// Whistle runtime that records how many native calls overlap.
final class ExclusiveAccessRuntime: WhistleRuntime, @unchecked Sendable {
    let maxConcurrent: LockedBox<Int>
    let callsAfterUnload = LockedBox(0)
    private let active: LockedBox<Int>
    private let unloaded = LockedBox(false)

    /// Pass the same boxes to several runtimes to count overlap across them.
    init(active: LockedBox<Int> = LockedBox(0), maxConcurrent: LockedBox<Int> = LockedBox(0)) {
        self.active = active
        self.maxConcurrent = maxConcurrent
    }

    var isUnloaded: Bool { unloaded.value }

    fileprivate func native() async {
        if unloaded.value { callsAfterUnload.withLock { $0 += 1 } }
        let n = active.withLock { $0 += 1; return $0 }
        maxConcurrent.withLock { $0 = max($0, n) }
        await uncancellableSleep(milliseconds: 1)
        active.withLock { $0 -= 1 }
    }

    func transcribe(audioSamples: [Float], language: String?, keywords: [String]) async throws -> WhistleTranscriptionOutput {
        await native()
        return WhistleTranscriptionOutput(text: "x")
    }
    func makeStreamSession(language: String?, keywords: [String]) async throws -> any LiveStreamSession {
        await native()
        return Session(runtime: self)
    }
    func unloadModels() async {
        await native()
        unloaded.withLock { $0 = true }
    }

    private struct Session: LiveStreamSession {
        let runtime: ExclusiveAccessRuntime
        func process(chunk: [Float]) async throws -> LiveStreamStep { await runtime.native(); return .empty }
        func stop() async throws -> LiveStreamStep { await runtime.native(); return .empty }
    }
}

// MARK: - Hotkey (#27, #33, #44, e94cb33)

@MainActor
private func hotkeyRegressions() async {
    typealias C = EventTapManager.Constants

    await Properties.check("#27 key state tracks only the configured Option key, and down/up callbacks alternate") { g in
        let trigger = g.pick(PTTTriggerKey.allCases)
        let flags = LockedBox<UInt64>(0)
        let manager = EventTapManager(trigger: trigger, environment: inertTapEnvironment(flags: flags))
        let edges = LockedBox<[Bool]>([])
        manager.onKeyDown = { edges.withLock { $0.append(true) } }
        manager.onKeyUp = { edges.withLock { $0.append(false) } }
        manager.start()
        var left = false, right = false
        for _ in 0..<g.int(1...25) {
            let isLeft = g.bool()
            if isLeft { left.toggle() } else { right.toggle() }
            // 0x200000 (numeric pad) was once mistaken for the right-Option mask.
            let raw = (left ? C.leftOptionMask : 0) | (right ? C.rightOptionMask : 0)
                | (left || right ? C.alternateMask : 0) | (g.bool() ? 0x20_0000 : 0)
            flags.withLock { $0 = raw }
            manager.processFlagsChanged(keyCode: isLeft ? C.leftOptionKeyCode : C.rightOptionKeyCode, flags: raw)
            let want = switch trigger { case .leftOption: left; case .rightOption: right; case .eitherOption: left || right }
            try require((manager.keyPressState == .pressed) == want, "\(trigger) left=\(left) right=\(right): \(manager.keyPressState)")
        }
        manager.stop()
        try require(manager.keyPressState == .released, "stuck key after stop()")
        for (i, down) in edges.value.enumerated() { try require(down == (i % 2 == 0), "edges \(edges.value)") }
        try require(edges.value.count % 2 == 0, "key-down without key-up: \(edges.value)")
    }

    await Properties.check("e94cb33 the lifecycle observer ends on the real state under concurrent start/stop", cases: 60) { g in
        let manager = EventTapManager(trigger: .rightOption, environment: inertTapEnvironment())
        let seen = LockedBox<[EventTapLifecycleState]>([])
        manager.onLifecycleStateChange = { state in seen.withLock { $0.append(state) } }
        let ops = (0..<g.int(2...16)).map { _ in g.bool() }
        DispatchQueue.concurrentPerform(iterations: ops.count) { i in
            if ops[i] { manager.start() } else { manager.stop() }
        }
        if let last = seen.value.last { try require(last == manager.lifecycleState, "observer \(last), manager \(manager.lifecycleState)") }
        for (a, b) in zip(seen.value, seen.value.dropFirst()) { try require(a != b, "duplicate \(a) in \(seen.value)") }
        manager.stop()
    }

    await Properties.check("#44 toggle taps inside the debounce window are ignored; key-up never acts") { g in
        let states: [DictationState] = [.idle, .recording, .transcribing, .inserting, .error("x")]
        let start = Date(timeIntervalSince1970: 1_000), gap = Double(g.int(0...600)) / 1_000, state = g.pick(states)
        let now = start.addingTimeInterval(gap)
        let tap = resolveTriggerAction(event: .keyDown, mode: .toggle, state: state, now: now, lastToggleAt: start)
        let want: TriggerAction = now.timeIntervalSince(start) < 0.25 ? .ignore : (state == .recording ? .stopDictation : .startDictation)
        try require(tap == want, "gap \(gap), \(state): \(tap)")
        try require(resolveTriggerAction(event: .keyUp, mode: .toggle, state: state, now: now, lastToggleAt: start) == .ignore, "key-up acted")
    }
}

// MARK: - Storage, settings, HUD (#34, #38, #54, cad83fb)

@MainActor
private func storageAndSettingsRegressions() async {
    await Properties.check("#43 history written before isIncomplete existed still loads") { g in
        let record = HistoryRecord(text: g.string(from: ["a", "é", "\n", "\"", "日"], length: 0...20),
                                   durationSeconds: Double(g.int(0...300)), engineIdentifier: "e", isIncomplete: g.bool())
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as! [String: Any]
        let legacy = g.bool()
        if legacy { json["isIncomplete"] = nil }
        let decoded = try JSONDecoder().decode(HistoryRecord.self, from: JSONSerialization.data(withJSONObject: json))
        try require(decoded.text == record.text && decoded.id == record.id, "text or id changed")
        try require(decoded.isIncomplete == (legacy ? false : record.isIncomplete), "isIncomplete changed")
    }

    await Properties.check("#54 live-insertion preference: new key wins, else the Whistle-era key, else off") { g in
        let suite = "prop.live.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let new = g.pick([nil, true, false]), old = g.pick([nil, true, false])
        if let new { defaults.set(new, forKey: DictationCoordinator.liveInsertionEnabledDefaultsKey) }
        if let old { defaults.set(old, forKey: DictationCoordinator.legacyWhistleLiveInsertionEnabledDefaultsKey) }
        try require(DictationCoordinator.resolvedLiveInsertionEnabled(defaults: defaults) == (new ?? old ?? false), "new \(String(describing: new)), old \(String(describing: old))")
    }

    await Properties.check("cad83fb permission polling runs only while its own window is open and access is missing", cases: 150) { g in
        let center = NotificationCenter(), granted = LockedBox(false)
        let coordinator = PermissionPollingCoordinator(pollInterval: .seconds(60), notificationCenter: center) {
            let all = granted.value
            return PermissionStatus(isAccessibilityGranted: all, isMicrophoneGranted: all, isInputMonitoringGranted: all)
        }
        let own = NSObject(), other = NSObject()
        coordinator.attachWindow(own)
        var open = true
        for _ in 0..<g.int(1...15) {
            switch g.int(0...5) {
            case 0: center.post(name: NSWindow.willCloseNotification, object: own); open = false
            case 1: center.post(name: NSWindow.didBecomeKeyNotification, object: own); open = true
            case 2: center.post(name: NSWindow.willCloseNotification, object: other)
            case 3: center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            case 4: coordinator.handleViewDisappear(); open = false
            default:
                granted.withLock { $0.toggle() }
                center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
            }
            if coordinator.state == .polling {
                try require(open, "polling with the window closed")
                try require(!coordinator.status.allGranted, "polling after all access was granted")
            } else if open {
                try require(coordinator.status.allGranted, "not polling while open with access missing")
            }
        }
    }

    // Finite machine: walk every reachable state instead of sampling.
    await Properties.check("#34 HUD: exhaustive walk, stale timers are inert and activity is always visible", cases: 1) { _ in
        let inputs: [DictationState] = [.idle, .recording, .transcribing, .inserting, .error("x")]
        var frontier = [(HUDPresentationStateMachine(), [UInt64](), [UInt64]())]
        for _ in 0..<6 {
            var next: [(HUDPresentationStateMachine, [UInt64], [UInt64])] = []
            for (machine, errorTokens, fadeTokens) in frontier {
                for input in inputs {
                    var m = machine
                    let actions = m.handle(.dictationStateChanged(input))
                    if input != .idle { try require(m.state == .showing || m.state == .errorCountdown, "\(input) hidden from \(machine.state)") }
                    if machine.state == .errorCountdown, m.state != .errorCountdown {
                        try require(actions.contains(.cancelErrorDismiss), "error timer leaked leaving countdown")
                    }
                    var errors = errorTokens, fades = fadeTokens
                    for case .scheduleErrorDismiss(let t) in actions { errors.append(t) }
                    for case .beginFadeOut(let t) in actions { fades.append(t) }
                    next.append((m, errors, fades))
                }
                for token in errorTokens.dropLast() + (machine.state == .errorCountdown ? [] : errorTokens.suffix(1)) {
                    var m = machine
                    try require(m.handle(.errorTimeoutFired(generation: token)).isEmpty && m.state == machine.state, "stale error timer acted")
                }
                for token in fadeTokens.dropLast() + (machine.state == .dismissing ? [] : fadeTokens.suffix(1)) {
                    var m = machine
                    try require(m.handle(.fadeOutCompleted(generation: token)).isEmpty && m.state == machine.state, "stale fade hid the HUD")
                }
            }
            frontier = next
        }
    }
}
