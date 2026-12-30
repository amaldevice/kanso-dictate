import Foundation

/// The example-based suites, in run order. Each is independent of the others.
@MainActor
let testSuites: [(name: String, run: @MainActor () async throws -> Void)] = [
    ("CoordinatorPipeline", { await runCoordinatorPipelineTests() }),
    ("WhisperActorState", { try await runWhisperActorStateTests() }),
    ("WhistleEngine", { try await runWhistleEngineTests() }),
    ("PeelListen", { try await runPeelListenTests() }),
    ("TinyASR", { try await runTinyASRTests() }),
    ("LiveInsertion", { try await runLiveInsertionTests() }),
    ("TriggerAndPolish", { runTriggerAndPolishTests() }),
    ("HUDStateMachine", { runHUDStateMachineTests() }),
    ("AudioRecorderState", { await runAudioRecorderStateTests() }),
    ("SecretStore", { runSecretStoreTests() }),
    ("PermissionPolling", { await runPermissionPollingTests() }),
    ("BatchJobPolling", { try await runBatchJobPollingTests() }),
    ("EventTapStateMachine", { await runEventTapStateMachineTests() }),
    ("LivePushBridge", { try await runLivePushBridgeTests() }),
    ("DeepgramLive", { try await runDeepgramLiveTests() }),
    ("LiveInsertionPreference", { await runLiveInsertionPreferenceTests() }),
    ("CloudflareDeepgramLive", { try await runCloudflareDeepgramLiveTests() }),
    ("AssemblyAILive", { try await runAssemblyAILiveTests() }),
    ("SpeechmaticsLive", { try await runSpeechmaticsLiveTests() }),
    ("MistralRealtimeLive", { try await runMistralRealtimeLiveTests() }),
    ("GeminiLive", { try await runGeminiLiveTests() }),
    ("OpenAIRealtimeLive", { try await runOpenAIRealtimeLiveTests() }),
    ("ElevenLabsLive", { try await runElevenLabsLiveTests() }),
    ("RevAILive", { try await runRevAILiveTests() }),
    ("HistoryLimit", { runHistoryLimitTests() }),
    ("InterruptedRecording", { await runInterruptedRecordingTests() }),
    ("LanguageReporting", { try await runLanguageReportingTests() }),
]

@MainActor
func runTestSuites(_ names: [String]) async throws {
    for name in names {
        guard let suite = testSuites.first(where: { $0.name == name }) else {
            print("Unknown suite \(name); have \(testSuites.map(\.name).joined(separator: ", "))")
            exit(2)
        }
        try await suite.run()
    }
}
