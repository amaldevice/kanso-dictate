import Combine
import Foundation
import AppKit
import KansoCore

private final class PipelineMockAudioRecorder: AudioRecordingService, @unchecked Sendable {
    var stubbedDuration: Double
    var isRecording: Bool = false
    var startCount = 0
    var stopCount = 0

    init(stubbedDuration: Double = 1.0) {
        self.stubbedDuration = stubbedDuration
    }

    func startRecording() throws {
        startCount += 1
        isRecording = true
    }

    func stopRecording() throws -> AudioRecording {
        stopCount += 1
        isRecording = false
        return AudioRecording(
            wavData: Data([0x52, 0x49, 0x46, 0x46]),
            samples: [0.0],
            durationSeconds: stubbedDuration
        )
    }
}

private final class ControllableSTTEngine: SpeechToTextEngine, @unchecked Sendable {
    let identifier = "mock.controllable.stt"
    let displayName = "Mock Controllable STT"
    let isLocal = true

    private let lock = NSLock()
    private var continuations: [CheckedContinuation<TranscriptionResult, Error>] = []
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var callCount = 0
    private(set) var cancellationObserved: [Bool] = []

    func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                callCount += 1
                continuations.append(continuation)
                let waiters = startedWaiters
                startedWaiters.removeAll()
                lock.unlock()

                for waiter in waiters {
                    waiter.resume()
                }
            }
        } onCancel: {
            lock.lock()
            cancellationObserved.append(true)
            lock.unlock()
        }
    }

    func waitForCall(count expectedCount: Int) async {
        while currentCallCount() < expectedCount {
            await withCheckedContinuation { waiter in
                enqueueWaiterIfNeeded(expectedCount: expectedCount, waiter: waiter)
            }
        }
    }

    private func currentCallCount() -> Int {
        lock.withLock { callCount }
    }

    private func enqueueWaiterIfNeeded(
        expectedCount: Int,
        waiter: CheckedContinuation<Void, Never>
    ) {
        let shouldResumeImmediately = lock.withLock { () -> Bool in
            if callCount >= expectedCount {
                return true
            }
            startedWaiters.append(waiter)
            return false
        }
        if shouldResumeImmediately {
            waiter.resume()
        }
    }

    /// Resumes the Nth (0-indexed) transcription call with text, ignoring Task cancellation
    /// so tests verify the coordinator's generation guard even for non-cooperative engines.
    func resumeCall(at index: Int, with text: String, language: String? = nil) {
        lock.lock()
        let continuation = continuations[index]
        lock.unlock()
        continuation.resume(returning: TranscriptionResult(
            text: text,
            durationSeconds: 1.0,
            engineIdentifier: identifier,
            language: language,
            timestamp: Date()
        ))
    }

    func failCall(at index: Int, with error: Error) {
        lock.lock()
        let continuation = continuations[index]
        lock.unlock()
        continuation.resume(throwing: error)
    }

    var observedCancellations: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancellationObserved.count
    }
}

@MainActor
private func makeTestCoordinator(
    recorder: AudioRecordingService,
    engine: SpeechToTextEngine
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let pasteboard = NSPasteboard.withUniqueName()
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_pipeline_history_\(UUID().uuidString).json")
    let historyStore = HistoryStore(fileURL: tempHistoryURL)
    let injector = TextInjector(restoreDelayMs: 50, pasteboard: pasteboard)
    let coordinator = DictationCoordinator(
        recorder: recorder,
        injector: injector,
        historyStore: historyStore,
        activeEngine: engine
    )
    return (coordinator, historyStore, {
        try? FileManager.default.removeItem(at: tempHistoryURL)
    })
}

@MainActor
private func testStaleTranscriptionIgnoredWhenSupersededByNewCycle() async {
    let recorder = PipelineMockAudioRecorder(stubbedDuration: 1.0)
    let engine = ControllableSTTEngine()
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    // Cycle 1: start -> stop -> suspended in .transcribing
    coordinator.startDictation()
    assert(coordinator.state == .recording, "Cycle 1 should be recording")
    coordinator.stopDictation()
    assert(coordinator.state == .transcribing, "Cycle 1 should be transcribing")
    await engine.waitForCall(count: 1)

    // Cycle 2 supersedes Cycle 1 while Cycle 1 is still transcribing
    coordinator.startDictation()
    assert(coordinator.state == .recording, "Cycle 2 startDictation must supersede .transcribing and enter .recording")
    assert(engine.observedCancellations == 1, "Superseded Cycle 1 task must be cancelled")

    // Stale Cycle 1 finishes even though it was cancelled
    engine.resumeCall(at: 0, with: "Stale first transcript")
    try? await Task.sleep(nanoseconds: 50_000_000)

    assert(coordinator.state == .recording, "Stale Cycle 1 must NOT overwrite Cycle 2 .recording state; got \(coordinator.state)")
    assert(coordinator.lastTranscribedText.isEmpty, "Stale Cycle 1 must NOT overwrite lastTranscribedText")
    assert(historyStore.records.isEmpty, "Stale Cycle 1 must NOT append to history")

    // Complete Cycle 2
    coordinator.stopDictation()
    assert(coordinator.state == .transcribing, "Cycle 2 should enter .transcribing")
    await engine.waitForCall(count: 2)
    engine.resumeCall(at: 1, with: "Fresh second transcript")

    var waits = 0
    while waits < 50 && coordinator.state != .idle {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }

    assert(coordinator.state == .idle, "Cycle 2 should complete and return to .idle; got \(coordinator.state)")
    assert(coordinator.lastTranscribedText == "Fresh second transcript", "lastTranscribedText should be Cycle 2 output")
    assert(historyStore.records.count == 1, "Only Cycle 2 should be recorded in history")
    assert(historyStore.records.first?.text == "Fresh second transcript")
}

@MainActor
private func testSupersededErrorAndMicroTapAbortIgnoreStaleTasks() async {
    let recorder = PipelineMockAudioRecorder(stubbedDuration: 1.0)
    let engine = ControllableSTTEngine()
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    var notifiedErrors: [String] = []
    coordinator.onErrorNotification = { message in
        notifiedErrors.append(message)
    }

    // 1. startDictation() while already .recording is a no-op
    coordinator.startDictation()
    assert(coordinator.state == .recording)
    coordinator.startDictation()
    assert(coordinator.state == .recording)
    assert(recorder.startCount == 1, "startDictation while already .recording must not restart recorder")

    // 2. Superseded .transcribing task failing with late error does not enter .error or notify
    coordinator.stopDictation()
    assert(coordinator.state == .transcribing)
    await engine.waitForCall(count: 1)

    coordinator.startDictation()
    assert(coordinator.state == .recording, "startDictation must supersede .transcribing")
    assert(engine.observedCancellations == 1, "Superseding .transcribing must cancel in-flight task")

    engine.failCall(at: 0, with: STTError.networkError("Stale network failure"))
    try? await Task.sleep(nanoseconds: 50_000_000)

    assert(coordinator.state == .recording, "Late error from superseded task must NOT overwrite .recording; got \(coordinator.state)")
    assert(notifiedErrors.isEmpty, "Late error from superseded task must NOT notify")

    // Complete Cycle 2 with a micro-tap (<0.3s) to abort cleanly back to .idle
    recorder.stubbedDuration = 0.1
    coordinator.stopDictation()
    assert(coordinator.state == .idle, "Micro-tap stopDictation must return to .idle")

    // 3. Rapid micro-tap cycle after superseding an in-flight transcription ignores late success
    recorder.stubbedDuration = 1.0
    coordinator.startDictation()
    coordinator.stopDictation()
    assert(coordinator.state == .transcribing)
    await engine.waitForCall(count: 2)

    coordinator.startDictation()
    recorder.stubbedDuration = 0.1
    coordinator.stopDictation()
    assert(coordinator.state == .idle, "Micro-tap cycle must return to .idle")

    engine.resumeCall(at: 1, with: "Ghost transcript after micro-tap")
    try? await Task.sleep(nanoseconds: 50_000_000)

    assert(coordinator.state == .idle, "Stale task after rapid micro-tap cycle must stay .idle")
    assert(coordinator.lastTranscribedText.isEmpty, "Stale task must NOT set lastTranscribedText")
    assert(historyStore.records.isEmpty, "Stale task must NOT add history record")
}

@MainActor
private func testOutOfOrderCompletionAcrossRapidCycles() async {
    let recorder = PipelineMockAudioRecorder(stubbedDuration: 1.0)
    let engine = ControllableSTTEngine()
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    // Cycle 1 enters .transcribing
    coordinator.startDictation()
    coordinator.stopDictation()
    await engine.waitForCall(count: 1)

    // Cycle 2 supersedes Cycle 1 and also enters .transcribing
    coordinator.startDictation()
    coordinator.stopDictation()
    await engine.waitForCall(count: 2)

    // Cycle 2 finishes FIRST and transitions coordinator back to .idle
    engine.resumeCall(at: 1, with: "Cycle 2 won")
    var waits = 0
    while waits < 50 && coordinator.state != .idle {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }
    assert(coordinator.state == .idle, "Cycle 2 should return coordinator to .idle")
    assert(coordinator.lastTranscribedText == "Cycle 2 won")
    assert(historyStore.records.count == 1)

    // Cycle 1 resolves AFTER Cycle 2 already completed
    engine.resumeCall(at: 0, with: "Cycle 1 late arrival")
    try? await Task.sleep(nanoseconds: 50_000_000)

    assert(coordinator.state == .idle, "Late Cycle 1 must NOT perturb .idle state")
    assert(coordinator.lastTranscribedText == "Cycle 2 won", "Late Cycle 1 must NOT overwrite Cycle 2 transcript")
    assert(historyStore.records.count == 1, "Late Cycle 1 must NOT append duplicate history record")
}

@MainActor
func runCoordinatorPipelineTests() async {
    await testStaleTranscriptionIgnoredWhenSupersededByNewCycle()
    print("✔ DictationCoordinator stale transcription superseded by new cycle verified")
    await testSupersededErrorAndMicroTapAbortIgnoreStaleTasks()
    print("✔ DictationCoordinator superseded error and micro-tap stale-task ignoring verified")
    await testOutOfOrderCompletionAcrossRapidCycles()
    print("✔ DictationCoordinator out-of-order stale completion across rapid cycles verified")
    await testLivePreviewStreamsAndFinalizesOnRelease()
    print("✔ DictationCoordinator live preview streaming and final flush verified")
    await testLivePreviewFreezesOnFinalStepBeforeBatchPaste()
    print("✔ DictationCoordinator live preview freezes on final step before batch paste verified")
    await testLiveMicroTapDiscardsPreview()
    print("✔ DictationCoordinator live micro-tap discards preview verified")
    await testLiveErrorFallsBackToBatch()
    print("✔ DictationCoordinator live error falls back to batch verified")
    await testLiveEngineSwitchMidRecordingCancelsPreview()
    print("✔ DictationCoordinator engine switch mid-live-recording cancels preview verified")
    await testLiveInsertionAppendsCommittedDeltasAndRestoresClipboard()
    print("✔ DictationCoordinator live insertion appends deltas and restores clipboard verified")
    await testLiveInsertionFocusLossPausesAndSavesToHistory()
    print("✔ DictationCoordinator live insertion focus-loss path verified")
    await testLiveInsertionStreamErrorRecordsPartialAsIncomplete()
    print("✔ DictationCoordinator live insertion stream-error partial history verified")
    await testFailedPasteKeepsTranscriptInHistory()
    print("✔ DictationCoordinator failed paste keeps transcript in history verified")
    await testFailedLivePasteKeepsFullTranscriptInHistory()
    print("✔ DictationCoordinator failed live paste keeps full transcript verified")
    await testLiveInsertionStreamDeadBeforeTextFallsBackToBatch()
    print("✔ DictationCoordinator live insertion batch fallback verified")
    await testLiveInsertionMicroTapInsertsNothing()
    print("✔ DictationCoordinator live insertion micro-tap verified")
    await testDeepgramShapedLiveInsertionReconstructsExactly()
    print("✔ DictationCoordinator Deepgram-shaped live insertion reconstructs exactly verified")
    await testRecordingDurationCapStopsSessionWithWarning()
    print("✔ DictationCoordinator recording duration cap and warning verified")
    await testSetEngineSameIdentifierKeepsLiveSession()
    print("✔ DictationCoordinator same-identifier reconfiguration keeps live session verified")
    await testBatchTranscriptPolishAppliedBeforePaste()
    print("✔ DictationCoordinator batch transcript polish verified")
    await testBatchPolishStandaloneIFollowsResultLanguage()
    print("✔ DictationCoordinator batch polish follows result language verified")
}

@MainActor
private func makeInsertionCoordinator(
    recorder: PipelineMockChunkRecorder,
    engine: ControllableLiveEngine,
    pasteboard: NSPasteboard,
    frontmost: LockedBox<pid_t?>,
    pasteKeystroke: (@Sendable () throws -> Void)? = nil
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let injector = TextInjector(restoreDelayMs: 0, pasteboard: pasteboard, frontmostPIDProvider: { frontmost.value }, pasteKeystroke: pasteKeystroke)
    let tempHistoryURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("test_insertion_history_\(UUID().uuidString).json")
    let historyStore = HistoryStore(fileURL: tempHistoryURL)
    let coordinator = DictationCoordinator(
        recorder: recorder,
        injector: injector,
        historyStore: historyStore,
        activeEngine: engine
    )
    coordinator.liveInsertionEnabled = true
    return (coordinator, historyStore, {
        try? FileManager.default.removeItem(at: tempHistoryURL)
    })
}

@MainActor
private func testLiveInsertionAppendsCommittedDeltasAndRestoresClipboard() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 3.0)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }

    coordinator.startDictation()
    assert(coordinator.state == .recording)

    recorder.pushChunk([0.1]) // delta "", pending only: nothing inserted yet
    await pollUntil { coordinator.livePendingText == "Turn off the kitchen." }
    assert(coordinator.liveInsertedText.isEmpty, "Pending must never be inserted")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard untouched until first commit")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the" }
    assert(pasteboard.string(forType: .string) == "Turn off the", "First committed delta must be staged verbatim")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the kitchen lights." }
    assert(
        pasteboard.string(forType: .string) == " kitchen lights.",
        "Second append must stage only the new suffix (with joining space), got '\(pasteboard.string(forType: .string) ?? "nil")'"
    )

    coordinator.stopDictation()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Live insertion cycle should finish at .idle, got \(coordinator.state)")
    assert(coordinator.lastTranscribedText == "Turn off the kitchen lights. Please.", "Got '\(coordinator.lastTranscribedText)'")
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the kitchen lights. Please.")
    assert(historyStore.records.first?.isIncomplete == false, "Successful insertion must not be flagged incomplete")
    assert(engine.batchCallCount == 0, "Live insertion must not paste via batch")
    assert(engine.sessions.first?.stopCount == 1, "Stream session must be stopped exactly once")
    assert(
        pasteboard.string(forType: .string) == "ORIGINAL",
        "Clipboard must be restored after final flush, got '\(pasteboard.string(forType: .string) ?? "nil")'"
    )
    assert(coordinator.liveInsertedText.isEmpty && coordinator.liveCommittedText.isEmpty, "Live state must clear after completion")
}

@MainActor
private func testLiveInsertionFocusLossPausesAndSavesToHistory() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 3.0)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }

    var notifiedErrors: [String] = []
    coordinator.onErrorNotification = { notifiedErrors.append($0) }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the" }

    // User switches apps; next commit must not be inserted anywhere.
    frontmost.withLock { $0 = 200 }
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertionPaused }
    assert(coordinator.liveInsertionPaused, "HUD pause flag must be published")
    assert(coordinator.liveInsertedText == "Turn off the", "Inserted text must freeze at focus loss")
    assert(pasteboard.string(forType: .string) == "Turn off the", "Focus-lost delta must not be staged")

    coordinator.stopDictation()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Focus-loss finish should complete at .idle, got \(coordinator.state)")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must still be restored")
    assert(engine.batchCallCount == 0, "Remainder must never be batch-pasted into the new frontmost app")
    assert(historyStore.records.count == 1, "Full text must remain available in history")
    assert(
        historyStore.records.first?.text == "Turn off the kitchen lights. Please.",
        "History must hold the full transcript, got '\(historyStore.records.first?.text ?? "nil")'"
    )
    assert(historyStore.records.first?.isIncomplete == true, "Undelivered transcript must be flagged incomplete")
    assert(notifiedErrors.contains { $0.contains("paused") }, "User must be told insertion paused, got \(notifiedErrors)")
}

@MainActor
private func testLiveInsertionStreamErrorRecordsPartialAsIncomplete() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 3.0)
    let engine = scriptedLiveEngine()
    engine.errorOnProcessIndex = 2 // third process throws
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the" }
    recorder.pushChunk([0.1]) // throws in stream session

    coordinator.stopDictation()
    await pollUntil {
        if case .error = coordinator.state { return true }
        return false
    }
    if case .error(let message) = coordinator.state {
        assert(message.contains("simulated stream failure"), "Error must surface stream failure, got \(message)")
    } else {
        assertionFailure("Stream failure with insertion must end in .error, got \(coordinator.state)")
    }
    try? await Task.sleep(nanoseconds: 50_000_000)
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored on failure path")
    assert(historyStore.records.count == 1, "Partial inserted text must be recorded")
    assert(historyStore.records.first?.text == "Turn off the", "History must hold only what was inserted, got '\(historyStore.records.first?.text ?? "nil")'")
    assert(historyStore.records.first?.isIncomplete == true, "Partial delivery must be flagged incomplete")
    assert(coordinator.lastTranscribedText == "Turn off the")
    assert(engine.batchCallCount == 0, "No duplicate insertion from any retry")
}

private func errorMessage(_ state: DictationState) -> String? {
    if case .error(let message) = state { return message }
    return nil
}

@MainActor
private func testFailedPasteKeepsTranscriptInHistory() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: PipelineMockChunkRecorder(), engine: engine, pasteboard: pasteboard, frontmost: LockedBox(100),
        pasteKeystroke: { throw TextInjectorError.eventCreationFailed }
    )
    defer { cleanup() }
    coordinator.liveInsertionEnabled = false // one-shot batch paste

    coordinator.startDictation()
    coordinator.stopDictation()
    await pollUntil { errorMessage(coordinator.state) != nil }
    assert(errorMessage(coordinator.state)?.contains("saved to history") == true, "Got \(coordinator.state)")
    assert(historyStore.records.map(\.text) == ["Batch fallback final"], "Unpasted transcript must be saved, got \(historyStore.records)")
    assert(historyStore.records.first?.isIncomplete == true)
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored")
}

/// The paste fails on the first or the second delta: either way the stream
/// keeps running and history gets everything that was said, exactly once.
@MainActor
private func testFailedLivePasteKeepsFullTranscriptInHistory() async {
    for failingPaste in 1...2 {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("ORIGINAL", forType: .string)
        let recorder = PipelineMockChunkRecorder(stubbedDuration: 3.0)
        let engine = scriptedLiveEngine()
        let pastes = LockedBox(0)
        let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
            recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: LockedBox(100),
            pasteKeystroke: {
                let count = pastes.withLock { $0 += 1; return $0 }
                if count >= failingPaste { throw TextInjectorError.eventCreationFailed }
            }
        )
        defer { cleanup() }

        coordinator.startDictation()
        for _ in 0..<3 { recorder.pushChunk([0.1]) }
        await pollUntil { coordinator.liveCommittedText == "Turn off the kitchen lights." }
        coordinator.stopDictation()
        await pollUntil { errorMessage(coordinator.state) != nil }
        assert(errorMessage(coordinator.state)?.contains("Live insertion failed") == true, "Got \(coordinator.state)")
        assert(historyStore.records.map(\.text) == ["Turn off the kitchen lights. Please."], "Got \(historyStore.records.map(\.text))")
        assert(historyStore.records.first?.isIncomplete == true)
        assert(pastes.value == failingPaste, "No paste may follow a failed one")
        assert(engine.batchCallCount == 0, "The stream was healthy: no batch request")
        assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored")
    }
}

@MainActor
private func testLiveInsertionStreamDeadBeforeTextFallsBackToBatch() async {
    enum Case: CaseIterable { case pasted, focusLost, batchFails }
    for scenario in Case.allCases {
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        pasteboard.setString("ORIGINAL", forType: .string)
        let frontmost = LockedBox<pid_t?>(100)
        let recorder = PipelineMockChunkRecorder(stubbedDuration: 3.0)
        let engine = scriptedLiveEngine()
        engine.errorOnProcessIndex = 0
        engine.finalStep = LiveStreamStep(committedDelta: "", pendingText: "", language: "en")
        if scenario == .batchFails { engine.batchError = STTError.networkError("simulated batch failure") }
        let staged = LockedBox<[String]>([])
        let board = LockedBox(pasteboard)
        let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
            recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost,
            pasteKeystroke: {
                let text = board.value.string(forType: .string) ?? "nil"
                staged.withLock { $0.append(text) }
            }
        )
        defer { cleanup() }
        var notices: [String] = []
        coordinator.onErrorNotification = { notices.append($0) }

        coordinator.startDictation()
        recorder.pushChunk([0.1]) // throws in the stream session
        await pollUntil { engine.sessions.first?.stopCount == 1 }
        if scenario == .focusLost { frontmost.withLock { $0 = 200 } }
        coordinator.stopDictation()
        await pollUntil { coordinator.state != .transcribing }

        assert(engine.batchCallCount == 1, "Exactly one batch request, got \(engine.batchCallCount)")
        assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard must be restored")
        switch scenario {
        case .pasted, .focusLost:
            assert(coordinator.state == .idle, "Got \(coordinator.state)")
            assert(staged.value == (scenario == .pasted ? ["Batch fallback final"] : []), "Got \(staged.value)")
            assert(historyStore.records.map(\.text) == ["Batch fallback final"], "Got \(historyStore.records)")
            assert(historyStore.records.first?.isIncomplete == (scenario == .focusLost))
            assert(notices.count == 1 && notices[0].contains("Full transcription was used"), "Got \(notices)")
        case .batchFails:
            let message = errorMessage(coordinator.state) ?? ""
            assert(message.contains("simulated stream failure") && message.contains("simulated batch failure"), "Got \(coordinator.state)")
            assert(staged.value.isEmpty && historyStore.records.isEmpty, "Nothing was transcribed")
        }
    }
}

@MainActor
private func testRecordingDurationCapStopsSessionWithWarning() async {
    let recorder = PipelineMockAudioRecorder(stubbedDuration: 10.0)
    let engine = ControllableSTTEngine()
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }
    coordinator.maxRecordingDuration = 0.3

    // Record the state when the warning publishes: polling for it can resume
    // after the short warning window has already elapsed on a loaded machine.
    var stateAtWarning: DictationState?
    let warning = coordinator.$liveSessionNearLimit.filter { $0 }.sink { _ in
        stateAtWarning = coordinator.state
    }
    defer { warning.cancel() }

    coordinator.startDictation()
    assert(coordinator.state == .recording)
    assert(!coordinator.liveSessionNearLimit, "Warning must not fire immediately")

    // Warning fires before the cap ends the session.
    await pollUntil { stateAtWarning != nil }
    assert(stateAtWarning == .recording, "Near-limit warning must publish while still recording, got \(String(describing: stateAtWarning))")

    // Cap ends the session exactly like a release (batch transcribe runs).
    await engine.waitForCall(count: 1)
    engine.resumeCall(at: 0, with: "capped transcript")
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Capped session should finish at .idle, got \(coordinator.state)")
    assert(coordinator.lastTranscribedText == "Capped transcript", "Batch polish applies, got '\(coordinator.lastTranscribedText)'")
    assert(historyStore.records.count == 1, "Capped dictation must still record history")
    assert(!coordinator.liveSessionNearLimit, "Warning must clear after the session ends")
    assert(recorder.stopCount == 1, "Cap must stop the recorder exactly once")
}

@MainActor
private func testSetEngineSameIdentifierKeepsLiveSession() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 2.0)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the" }

    // Settings saves recreate the engine instance with the same identifier
    // (e.g. toggling trigger mode): the live session must be left untouched.
    let reconfigured = scriptedLiveEngine()
    coordinator.setEngine(reconfigured)
    assert(coordinator.state == .recording)
    assert(coordinator.liveCommittedText == "Turn off the", "Same-provider reconfiguration must keep the preview")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the kitchen lights." }
    assert(engine.sessions.first?.stopCount == 0, "Original session must not be stopped by reconfiguration")

    coordinator.stopDictation()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Got \(coordinator.state)")
    assert(historyStore.records.count == 1, "Exactly one delivery expected")
    assert(engine.sessions.first?.stopCount == 1, "Session stops exactly once, at release")
}

@MainActor
private func testBatchTranscriptPolishAppliedBeforePaste() async {
    let recorder = PipelineMockAudioRecorder(stubbedDuration: 1.0)
    let engine = ControllableSTTEngine()
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    coordinator.stopDictation()
    await engine.waitForCall(count: 1)
    engine.resumeCall(at: 0, with: "hello  world . i think this works", language: "en")
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Hello world. I think this works",
        "Batch text must be polished before paste/history, got '\(coordinator.lastTranscribedText)'"
    )
    assert(historyStore.records.first?.text == "Hello world. I think this works")
}

@MainActor
private func testBatchPolishStandaloneIFollowsResultLanguage() async {
    let cases: [(language: String?, expected: String)] = [
        ("english", "Think I can"),
        ("en-US", "Think I can"),
        ("pl", "Think i can"),
        ("it", "Think i can"),
        (nil, "Think i can"),
    ]
    for testCase in cases {
        let recorder = PipelineMockAudioRecorder(stubbedDuration: 1.0)
        let engine = ControllableSTTEngine()
        let historyStore = isolatedHistoryStore()
        let coordinator = DictationCoordinator(
            recorder: recorder,
            injector: isolatedInjector(),
            historyStore: historyStore,
            activeEngine: engine
        )

        coordinator.startDictation()
        coordinator.stopDictation()
        await engine.waitForCall(count: 1)
        engine.resumeCall(at: 0, with: "think i can", language: testCase.language)
        await pollUntil { coordinator.state == .idle }
        assert(
            coordinator.lastTranscribedText == testCase.expected,
            "Language \(String(describing: testCase.language)) must give '\(testCase.expected)', got '\(coordinator.lastTranscribedText)'"
        )
    }
}

@MainActor
private func testLiveInsertionMicroTapInsertsNothing() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 0.1)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the" }

    coordinator.stopDictation()
    assert(coordinator.state == .idle, "Micro-tap must return to .idle synchronously")
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(historyStore.records.isEmpty, "Micro-tap must not record history")
    assert(coordinator.lastTranscribedText.isEmpty, "Micro-tap must not set transcript")
    assert(
        pasteboard.string(forType: .string) == "ORIGINAL",
        "Micro-tap session cleanup must restore the clipboard, got '\(pasteboard.string(forType: .string) ?? "nil")'"
    )
    assert(engine.batchCallCount == 0)
}

/// #54: Deepgram-shaped steps through the same insertion path Whistle
/// uses. Interims arrive mid-word ("Turn off the li", "lights pleas")
/// and must never be inserted; finals land as staged suffixes whose
/// concatenation plus the stop-flush suffix reconstructs the committed
/// transcript exactly — no missing or duplicated boundary text. The
/// expected transcript is an independent literal, not derived by
/// re-running the joining rule under test.
@MainActor
private func testDeepgramShapedLiveInsertionReconstructsExactly() async {
    let pasteboard = NSPasteboard.withUniqueName()
    pasteboard.clearContents()
    pasteboard.setString("ORIGINAL", forType: .string)
    let frontmost = LockedBox<pid_t?>(100)
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 4.0)
    let engine = scriptedLiveEngine()
    engine.scriptedSteps = [
        // Interim only, cut mid-word: nothing may be inserted yet.
        LiveStreamStep(committedDelta: "", pendingText: "Turn off the li", language: "en"),
        // First final; the next segment's interim is again mid-word.
        LiveStreamStep(committedDelta: "Turn off the", pendingText: "lights pleas", language: "en"),
        LiveStreamStep(committedDelta: "lights please.", pendingText: "", language: "en"),
    ]
    // Flush-only final (arrives via stop()), carrying its leading space.
    engine.finalStep = LiveStreamStep(committedDelta: " Thank you.", pendingText: "", language: "en")
    engine.batchResultText = "batch must not be used"
    let (coordinator, historyStore, cleanup) = makeInsertionCoordinator(
        recorder: recorder, engine: engine, pasteboard: pasteboard, frontmost: frontmost
    )
    defer { cleanup() }

    coordinator.startDictation()

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.livePendingText == "Turn off the li" }
    assert(coordinator.liveInsertedText.isEmpty, "Mid-word interim must never be inserted")
    assert(pasteboard.string(forType: .string) == "ORIGINAL", "Clipboard untouched until first final")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the" }
    let stagedFirst = pasteboard.string(forType: .string)
    assert(stagedFirst == "Turn off the", "First final must stage verbatim, got '\(stagedFirst ?? "nil")'")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveInsertedText == "Turn off the lights please." }
    let stagedSecond = pasteboard.string(forType: .string)
    assert(
        stagedSecond == " lights please.",
        "Second final must stage only its suffix (single joining space), got '\(stagedSecond ?? "nil")'"
    )

    coordinator.stopDictation()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Deepgram-shaped insertion should finish at .idle, got \(coordinator.state)")

    // Boundary exactness: staged suffixes + release flush == committed.
    let expectedText = "Turn off the lights please. Thank you."
    assert((stagedFirst ?? "") + (stagedSecond ?? "") == "Turn off the lights please.")
    assert(
        coordinator.lastTranscribedText == expectedText,
        "Inserted deltas plus flush must reconstruct exactly, got '\(coordinator.lastTranscribedText)'"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == expectedText, "History must hold the reconstructed transcript")
    assert(historyStore.records.first?.isIncomplete == false, "Complete insertion must not be flagged incomplete")
    assert(engine.batchCallCount == 0, "Live insertion must never fall back to batch paste")
    assert(engine.sessions.first?.stopCount == 1, "Stream session must be stopped exactly once")
    assert(
        pasteboard.string(forType: .string) == "ORIGINAL",
        "Clipboard must be restored exactly once at finish, got '\(pasteboard.string(forType: .string) ?? "nil")'"
    )
}

private final class PipelineMockChunkRecorder: ChunkedAudioRecordingService, @unchecked Sendable {
    var stubbedDuration: Double
    var isRecording: Bool = false

    private let lock = NSLock()
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var _emittedChunkCount = 0

    init(stubbedDuration: Double = 2.0) {
        self.stubbedDuration = stubbedDuration
    }

    var emittedChunkCount: Int { lock.withLock { _emittedChunkCount } }

    func makeChunkStream(chunkSize: Int) -> AsyncStream<[Float]> {
        AsyncStream { continuation in
            self.lock.withLock { self.continuation = continuation }
        }
    }

    func pushChunk(_ samples: [Float]) {
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            _emittedChunkCount += 1
            return continuation
        }
        cont?.yield(samples)
    }

    func startRecording() throws {
        isRecording = true
    }

    func stopRecording() throws -> AudioRecording {
        isRecording = false
        let cont = lock.withLock { () -> AsyncStream<[Float]>.Continuation? in
            defer { continuation = nil }
            return continuation
        }
        cont?.finish()
        return AudioRecording(
            wavData: Data([0x52, 0x49, 0x46, 0x46]),
            samples: [0.0],
            durationSeconds: stubbedDuration
        )
    }
}

private final class MockLiveSession: LiveStreamSession, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [LiveStreamStep]
    private let finalStep: LiveStreamStep
    private let errorOnProcessIndex: Int?
    private var _processCount = 0
    private var _stopCount = 0

    init(steps: [LiveStreamStep], finalStep: LiveStreamStep, errorOnProcessIndex: Int? = nil) {
        self.steps = steps
        self.finalStep = finalStep
        self.errorOnProcessIndex = errorOnProcessIndex
    }

    var stopCount: Int { lock.withLock { _stopCount } }

    func process(chunk: [Float]) async throws -> LiveStreamStep {
        let index = lock.withLock { () -> Int in
            defer { _processCount += 1 }
            return _processCount
        }
        if let errorOnProcessIndex, index == errorOnProcessIndex {
            throw STTError.networkError("simulated stream failure")
        }
        return lock.withLock {
            if steps.isEmpty { return LiveStreamStep(committedDelta: "", pendingText: "", language: "en") }
            return steps.removeFirst()
        }
    }

    func stop() async throws -> LiveStreamStep {
        lock.withLock { _stopCount += 1 }
        return finalStep
    }
}

private final class ControllableLiveEngine: LiveStreamingEngine, @unchecked Sendable {
    let identifier = "mock.live.whistle"
    let displayName = "Mock Live Whistle"
    let isLocal = true

    private let lock = NSLock()
    private var _batchCallCount = 0
    private var _sessions: [MockLiveSession] = []
    var batchResultText = "batch fallback final"
    var scriptedSteps: [LiveStreamStep] = []
    var finalStep = LiveStreamStep(committedDelta: "", pendingText: "", language: "en")
    var errorOnProcessIndex: Int?
    var batchError: Error?

    var batchCallCount: Int { lock.withLock { _batchCallCount } }
    var sessions: [MockLiveSession] { lock.withLock { _sessions } }

    func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        lock.withLock { _batchCallCount += 1 }
        if let batchError { throw batchError }
        return TranscriptionResult(
            text: batchResultText,
            durationSeconds: 1.0,
            engineIdentifier: identifier,
            timestamp: Date()
        )
    }

    func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let session = MockLiveSession(
            steps: scriptedSteps,
            finalStep: finalStep,
            errorOnProcessIndex: errorOnProcessIndex
        )
        lock.withLock { _sessions.append(session) }
        return session
    }
}

private func scriptedLiveEngine() -> ControllableLiveEngine {
    let engine = ControllableLiveEngine()
    engine.scriptedSteps = [
        LiveStreamStep(committedDelta: "", pendingText: "Turn off the kitchen.", language: "en"),
        LiveStreamStep(committedDelta: "Turn off the", pendingText: "kitchen lights.", language: "en"),
        LiveStreamStep(committedDelta: "kitchen lights.", pendingText: "", language: "en"),
    ]
    engine.finalStep = LiveStreamStep(committedDelta: " Please.", pendingText: "", language: "en")
    return engine
}

@MainActor
private func pollUntil(_ condition: () -> Bool) async {
    var waits = 0
    while waits < 100 && !condition() {
        try? await Task.sleep(nanoseconds: 20_000_000)
        waits += 1
    }
}

@MainActor
private func makeLiveTestCoordinator(
    recorder: PipelineMockChunkRecorder,
    engine: SpeechToTextEngine
) -> (coordinator: DictationCoordinator, historyStore: HistoryStore, cleanup: () -> Void) {
    let (coordinator, historyStore, cleanup) = makeTestCoordinator(recorder: recorder, engine: engine)
    return (coordinator, historyStore, cleanup)
}

@MainActor
private func testLivePreviewStreamsAndFinalizesOnRelease() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 2.0)
    let engine = scriptedLiveEngine()
    // Batch result for the same audio; #42 pastes THIS, never the live text.
    engine.batchResultText = "Turn off the kitchen lights. Please."
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    assert(coordinator.state == .recording, "Live dictation should be recording")
    assert(coordinator.liveCommittedText.isEmpty && coordinator.livePendingText.isEmpty)

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.livePendingText == "Turn off the kitchen." }
    assert(coordinator.livePendingText == "Turn off the kitchen.", "Pending tail should preview, got '\(coordinator.livePendingText)'")
    assert(coordinator.liveCommittedText.isEmpty, "Nothing committed after first pass, got '\(coordinator.liveCommittedText)'")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the" }
    assert(coordinator.liveCommittedText == "Turn off the", "Got '\(coordinator.liveCommittedText)'")
    assert(coordinator.livePendingText == "kitchen lights.", "Got '\(coordinator.livePendingText)'")

    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the kitchen lights." }
    assert(coordinator.liveCommittedText == "Turn off the kitchen lights.", "Committed must be append-only monotonic, got '\(coordinator.liveCommittedText)'")

    coordinator.stopDictation()
    assert(coordinator.state == .transcribing, "Release should enter .transcribing while flushing, got \(coordinator.state)")
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Live cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the kitchen lights. Please.",
        "Final delta must join without double space, got '\(coordinator.lastTranscribedText)'"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the kitchen lights. Please.")
    assert(historyStore.records.first?.engineIdentifier == engine.identifier)
    assert(engine.batchCallCount == 1, "Release must paste the batch transcript (per #42 scope), exactly once")
    assert(engine.sessions.count == 1 && engine.sessions.first?.stopCount == 1, "Session must be stopped exactly once")
    assert(coordinator.liveCommittedText.isEmpty && coordinator.livePendingText.isEmpty, "Preview must clear after completion")
    assert(coordinator.liveChunkLag == 0, "No chunk lag expected after completion, got \(coordinator.liveChunkLag)")
}

private final class GatedBatchLiveEngine: LiveStreamingEngine, @unchecked Sendable {
    let identifier = "mock.live.gated"
    let displayName = "Mock Gated Live Engine"
    let isLocal = true

    private let lock = NSLock()
    private var _batchCallCount = 0
    private var batchContinuation: CheckedContinuation<TranscriptionResult, Error>?
    private var _sessions: [MockLiveSession] = []
    var scriptedSteps: [LiveStreamStep] = []
    var finalStep = LiveStreamStep(committedDelta: "", pendingText: "", language: "en")
    var batchResultText = "gated batch transcript"

    var batchCallCount: Int { lock.withLock { _batchCallCount } }
    var sessions: [MockLiveSession] { lock.withLock { _sessions } }

    func transcribe(
        audioData: Data,
        language: String?,
        prompt: String?
    ) async throws -> TranscriptionResult {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            _batchCallCount += 1
            batchContinuation = continuation
            lock.unlock()
        }
    }

    func resumeBatch() {
        lock.lock()
        let continuation = batchContinuation
        batchContinuation = nil
        lock.unlock()
        continuation?.resume(returning: TranscriptionResult(
            text: batchResultText,
            durationSeconds: 1.0,
            engineIdentifier: identifier,
            timestamp: Date()
        ))
    }

    func makeLiveStreamSession(language: String?) async throws -> any LiveStreamSession {
        let session = MockLiveSession(steps: scriptedSteps, finalStep: finalStep)
        lock.withLock { _sessions.append(session) }
        return session
    }
}

@MainActor
private func testLivePreviewFreezesOnFinalStepBeforeBatchPaste() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 2.0)
    let engine = GatedBatchLiveEngine()
    engine.scriptedSteps = [
        LiveStreamStep(committedDelta: "Turn off the", pendingText: "lights please.", language: "en"),
    ]
    // Like a push provider's drained finals: only arrives via stop().
    engine.finalStep = LiveStreamStep(committedDelta: " lights please.", pendingText: "", language: "en")
    engine.batchResultText = "Turn off the lights please (batch)."
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    await pollUntil {
        coordinator.liveCommittedText == "Turn off the" && coordinator.livePendingText == "lights please."
    }
    assert(coordinator.liveCommittedText == "Turn off the", "Got '\(coordinator.liveCommittedText)'")

    coordinator.stopDictation()
    assert(coordinator.state == .transcribing, "Release should enter .transcribing while flushing, got \(coordinator.state)")

    // While the (gated) batch call is in flight, the preview must freeze on
    // the live-final text: process committed plus the stop-flush delta.
    await pollUntil { engine.batchCallCount == 1 }
    assert(engine.batchCallCount == 1, "Batch call must be in flight while the preview is frozen")
    assert(
        coordinator.liveCommittedText == "Turn off the lights please.",
        "Preview must freeze on live-final text before batch paste, got '\(coordinator.liveCommittedText)'"
    )
    assert(
        coordinator.livePendingText.isEmpty,
        "Freeze must apply the final step's pending snapshot, got '\(coordinator.livePendingText)'"
    )

    engine.resumeBatch()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Live cycle should finish at .idle, got \(coordinator.state)")
    assert(
        coordinator.lastTranscribedText == "Turn off the lights please (batch).",
        "Batch text must replace the frozen preview exactly once, got '\(coordinator.lastTranscribedText)'"
    )
    assert(historyStore.records.count == 1, "Exactly one history record expected")
    assert(historyStore.records.first?.text == "Turn off the lights please (batch).")
    assert(engine.batchCallCount == 1, "Batch must run exactly once")
    assert(engine.sessions.count == 1 && engine.sessions.first?.stopCount == 1, "Session must be stopped exactly once")
    assert(coordinator.liveCommittedText.isEmpty && coordinator.livePendingText.isEmpty, "Preview must clear after completion")
}

@MainActor
private func testLiveMicroTapDiscardsPreview() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 0.1)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the" }

    coordinator.stopDictation()
    assert(coordinator.state == .idle, "Micro-tap must return to .idle synchronously, got \(coordinator.state)")
    try? await Task.sleep(nanoseconds: 100_000_000)
    assert(historyStore.records.isEmpty, "Micro-tap must not record history")
    assert(coordinator.lastTranscribedText.isEmpty, "Micro-tap must not set transcript")
    assert(coordinator.liveCommittedText.isEmpty, "Micro-tap must discard preview text")
    assert(engine.batchCallCount == 0, "Micro-tap must not invoke batch transcription")
}

@MainActor
private func testLiveErrorFallsBackToBatch() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 2.0)
    let engine = scriptedLiveEngine()
    engine.errorOnProcessIndex = 1 // second chunk process throws
    engine.batchResultText = "batch fallback final"
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    var notifiedErrors: [String] = []
    coordinator.onErrorNotification = { message in notifiedErrors.append(message) }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.livePendingText == "Turn off the kitchen." }
    recorder.pushChunk([0.1]) // throws in session

    coordinator.stopDictation()
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Fallback should complete at .idle, got \(coordinator.state)")
    assert(coordinator.lastTranscribedText == "Batch fallback final", "Batch fallback text must be polished, got '\(coordinator.lastTranscribedText)'")
    assert(historyStore.records.count == 1, "Fallback transcript must be recorded once")
    assert(engine.batchCallCount == 1, "Batch fallback must run exactly once")
    assert(coordinator.livePendingText.isEmpty, "Preview must clear after fallback")
    assert(
        notifiedErrors.contains { $0.contains("simulated stream failure") },
        "Live failure must surface to the user, got \(notifiedErrors)"
    )
}

@MainActor
private func testLiveEngineSwitchMidRecordingCancelsPreview() async {
    let recorder = PipelineMockChunkRecorder(stubbedDuration: 2.0)
    let engine = scriptedLiveEngine()
    let (coordinator, historyStore, cleanup) = makeLiveTestCoordinator(recorder: recorder, engine: engine)
    defer { cleanup() }

    coordinator.startDictation()
    recorder.pushChunk([0.1])
    recorder.pushChunk([0.1])
    await pollUntil { coordinator.liveCommittedText == "Turn off the" }
    assert(coordinator.state == .recording)

    // Switch to a batch-only engine mid-recording (Settings hot-swap).
    let batchEngine = ControllableSTTEngine()
    coordinator.setEngine(batchEngine)
    assert(coordinator.state == .recording, "Recording continues after engine switch")
    assert(coordinator.liveCommittedText.isEmpty, "Preview must be discarded on switch")
    assert(coordinator.livePendingText.isEmpty, "Pending must be discarded on switch")
    try? await Task.sleep(nanoseconds: 50_000_000)
    assert(engine.sessions.first?.stopCount == 1, "Cancelled live session must be stopped exactly once")

    // Release now finishes through the new engine's batch path.
    coordinator.stopDictation()
    assert(coordinator.state == .transcribing)
    await batchEngine.waitForCall(count: 1)
    batchEngine.resumeCall(at: 0, with: "switched engine transcript")
    await pollUntil { coordinator.state == .idle }
    assert(coordinator.state == .idle, "Switched cycle should finish at .idle, got \(coordinator.state)")
    assert(coordinator.lastTranscribedText == "Switched engine transcript", "Batch text must be polished, got '\(coordinator.lastTranscribedText)'")
    assert(historyStore.records.count == 1, "Only the switched delivery may be recorded")
}
