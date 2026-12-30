import Foundation

/// Protocol abstracting audio recording capabilities for the dictation coordinator.
public protocol AudioRecordingService: Sendable {
    var isRecording: Bool { get }
    func startRecording() throws
    func stopRecording() throws -> AudioRecording
}

extension AudioRecorder: AudioRecordingService {}

/// Optional recording capability used by live-streaming STT engines:
/// emits fixed-size mono sample chunks (default 1 s at 16 kHz) as they are
/// captured, so transcription can run concurrently with recording.
/// The stream is unbounded-buffered — the audio thread never blocks and
/// chunks are never dropped; `emittedChunkCount` makes lag measurable.
public protocol ChunkedAudioRecordingService: AudioRecordingService {
    func makeChunkStream(chunkSize: Int) -> AsyncStream<[Float]>
    var emittedChunkCount: Int { get }
}

extension AudioRecorder: ChunkedAudioRecordingService {}

/// Optional recording capability: telling the coordinator that capture was
/// cut off while recording.
public protocol InterruptibleAudioRecordingService: AudioRecordingService {
    func setInterruptionHandler(_ handler: @escaping @Sendable () -> Void)
}

extension AudioRecorder: InterruptibleAudioRecordingService {}

/// Optional recording capability for UI that reacts to the speaker's voice.
public protocol AudioLevelProviding: Sendable {
    /// Current loudness, 0 (silence or not recording) to 1 (loud speech).
    var inputLevel: Float { get }
}

extension AudioRecorder: AudioLevelProviding {}
