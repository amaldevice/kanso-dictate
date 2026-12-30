import AppKit
import Foundation
import KansoCore

private struct Rig {
    let capture = PushedCaptureEngine()
    let recorder: AudioRecorder
    let coordinator: DictationCoordinator
    let history: HistoryStore
    let pasted = LockedBox<[String]>([])

    @MainActor
    init(engine: any SpeechToTextEngine, historyURL: URL? = nil, liveInsertion: Bool = false) {
        recorder = AudioRecorder(engine: capture)
        history = historyURL.map { HistoryStore(fileURL: $0) } ?? isolatedHistoryStore()
        let pasteboard = isolatedPasteboard()
        let name = pasteboard.name
        let pasted = self.pasted
        let injector = TextInjector(
            restoreDelayMs: 5, pasteboard: pasteboard, frontmostPIDProvider: { 1 },
            pasteKeystroke: {
                let text = NSPasteboard(name: name).string(forType: .string) ?? ""
                pasted.withLock { $0.append(text) }
            }
        )
        coordinator = DictationCoordinator(
            recorder: recorder, injector: injector, historyStore: history, activeEngine: engine
        )
        coordinator.liveInsertionEnabled = liveInsertion
        coordinator.feedbackSoundsEnabled = false
    }

    func speak(seconds: Double) {
        capture.push([Float](repeating: 0.1, count: Int(seconds * 16_000)))
    }
}

@MainActor
private func settle(_ condition: () -> Bool) async {
    for _ in 0..<200 where !condition() { try? await Task.sleep(nanoseconds: 10_000_000) }
}

@MainActor
func runInterruptedRecordingTests() async {
    await testRecorderReportsInputChangesOnlyWhileRecording()
    await testInputChangeEndsBatchDictation()
    await testInputChangeEndsLiveDictation()
    await testInputChangeWithTooLittleAudio()
    await testHistoryWriteFailureReachesTheUser()
}

@MainActor
private func testRecorderReportsInputChangesOnlyWhileRecording() async {
    let capture = PushedCaptureEngine()
    let recorder = AudioRecorder(engine: capture)
    let reports = LockedBox(0)
    recorder.setInterruptionHandler { reports.withLock { $0 += 1 } }
    capture.changeConfiguration()
    assert(reports.value == 0, "Nothing to interrupt while idle")
    try! recorder.startRecording()
    capture.changeConfiguration()
    assert(reports.value == 1)
    _ = try! recorder.stopRecording()
    capture.changeConfiguration()
    assert(reports.value == 1)
    print("✔ The recorder reports input changes only while recording")
}

@MainActor
private func testInputChangeEndsBatchDictation() async {
    let rig = Rig(engine: TaggedBatchEngine("mic"))
    rig.coordinator.startDictation()
    rig.speak(seconds: 1)
    rig.capture.changeConfiguration()
    await settle { rig.coordinator.state == .error("Microphone changed") }
    assert(rig.coordinator.state == .error("Microphone changed"), "\(rig.coordinator.state)")
    assert(!rig.recorder.isRecording)
    assert(rig.pasted.value.count == 1, "What was recorded is still pasted: \(rig.pasted.value)")
    assert(rig.history.records.count == 1 && rig.history.records[0].durationSeconds == 1)

    // The next dictation starts clean, and the key release that was still
    // held during the change does nothing.
    rig.coordinator.stopDictation()
    rig.coordinator.startDictation()
    rig.speak(seconds: 1)
    rig.coordinator.stopDictation()
    await settle { rig.coordinator.state == .idle }
    assert(rig.coordinator.state == .idle, "\(rig.coordinator.state)")
    print("✔ An input change ends a batch dictation like a release")
}

@MainActor
private func testInputChangeEndsLiveDictation() async {
    let engine = TaggedLiveEngine("mic")
    engine.scriptedDeltas = ["hello"]
    let rig = Rig(engine: engine, liveInsertion: true)
    rig.coordinator.startDictation()
    rig.speak(seconds: 1)
    await settle { !rig.pasted.value.isEmpty }
    rig.capture.changeConfiguration()
    await settle { rig.coordinator.state == .error("Microphone changed") }
    assert(rig.coordinator.state == .error("Microphone changed"), "\(rig.coordinator.state)")
    assert(rig.pasted.value == ["hello"], "\(rig.pasted.value)")
    assert(rig.history.records.map(\.text) == ["hello"])
    assert(rig.history.records.first?.isIncomplete == false)
    print("✔ An input change ends a live dictation and keeps its text")
}

@MainActor
private func testInputChangeWithTooLittleAudio() async {
    let rig = Rig(engine: TaggedBatchEngine("mic"))
    rig.coordinator.startDictation()
    rig.speak(seconds: 0.1)
    rig.capture.changeConfiguration()
    await settle { rig.coordinator.state == .error("Microphone changed") }
    assert(rig.coordinator.state == .error("Microphone changed"), "\(rig.coordinator.state)")
    assert(rig.pasted.value.isEmpty && rig.history.records.isEmpty)
    print("✔ An input change right after the start is still reported")
}

@MainActor
private func testHistoryWriteFailureReachesTheUser() async {
    let rig = Rig(engine: TaggedBatchEngine("mic"), historyURL: URL(fileURLWithPath: "/dev/null/history.json"))
    rig.coordinator.startDictation()
    rig.speak(seconds: 1)
    rig.coordinator.stopDictation()
    await settle { rig.coordinator.state == .error("History not saved to disk") }
    assert(rig.coordinator.state == .error("History not saved to disk"), "\(rig.coordinator.state)")
    assert(rig.pasted.value.count == 1, "The dictation itself still succeeds")
    print("✔ A history write failure is shown without failing the dictation")
}
