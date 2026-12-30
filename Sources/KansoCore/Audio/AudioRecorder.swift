import Foundation
import AVFoundation

/// Errors that can occur during audio recording operations.
public enum AudioRecorderError: Error, LocalizedError, Sendable, Equatable {
    case invalidHardwareFormat
    case converterInitializationFailed
    case conversionFailed(String)
    case engineFailedToStart(String)
    case notRecording
    case alreadyRecording

    public var errorDescription: String? {
        switch self {
        case .invalidHardwareFormat:
            return "Microphone hardware format is invalid or sample rate is zero."
        case .converterInitializationFailed:
            return "Failed to initialize AVAudioConverter from hardware format to 16kHz mono."
        case .conversionFailed(let reason):
            return "Audio format conversion failed: \(reason)"
        case .engineFailedToStart(let reason):
            return "AVAudioEngine failed to start: \(reason)"
        case .notRecording:
            return "AudioRecorder is not currently recording."
        case .alreadyRecording:
            return "AudioRecorder is already recording."
        }
    }
}

/// Thread-safe in-memory audio recording result.
public struct AudioRecording: Sendable {
    /// Canonical 16-bit 16kHz mono WAV container bytes in memory.
    public let wavData: Data
    /// Raw 32-bit floating point samples [-1.0, 1.0] at 16kHz (for WhisperKit).
    public let samples: [Float]
    /// Recorded audio duration in seconds.
    public let durationSeconds: Double

    public init(wavData: Data, samples: [Float], durationSeconds: Double) {
        self.wavData = wavData
        self.samples = samples
        self.durationSeconds = durationSeconds
    }
}

/// Explicit capture lifecycle states for `AudioRecorder`.
public enum AudioRecorderState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case stopping
}

/// Abstraction over `AVAudioEngine` input capture for deterministic testing.
public protocol AudioCaptureEngine: AnyObject, Sendable {
    func inputFormat() -> AVAudioFormat
    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        handler: @escaping (AVAudioPCMBuffer) -> Void
    )
    func removeTap()
    func prepare()
    func start() throws
    func stop()
    /// Calls `handler` when the input device changes and capture stops.
    func observeConfigurationChanges(_ handler: @escaping @Sendable () -> Void)
}

extension AudioCaptureEngine {
    /// Captures that have no device to lose.
    public func observeConfigurationChanges(_ handler: @escaping @Sendable () -> Void) {}
}

private final class SystemAudioCaptureEngine: AudioCaptureEngine, @unchecked Sendable {
    private let audioEngine = AVAudioEngine()
    private var observer: (any NSObjectProtocol)?

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func observeConfigurationChanges(_ handler: @escaping @Sendable () -> Void) {
        observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil
        ) { [weak self] _ in
            // A change that leaves the engine running loses no audio.
            if self?.audioEngine.isRunning == false { handler() }
        }
    }

    func inputFormat() -> AVAudioFormat {
        audioEngine.inputNode.inputFormat(forBus: 0)
    }

    func installTap(
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat,
        handler: @escaping (AVAudioPCMBuffer) -> Void
    ) {
        audioEngine.inputNode.installTap(onBus: 0, bufferSize: bufferSize, format: format) { buffer, _ in
            handler(buffer)
        }
    }

    func removeTap() {
        audioEngine.inputNode.removeTap(onBus: 0)
    }

    func prepare() {
        audioEngine.prepare()
    }

    func start() throws {
        try audioEngine.start()
    }

    func stop() {
        audioEngine.stop()
    }
}

/// Minimal, zero-disk-leak audio recorder using AVAudioEngine downsampled to 16kHz mono.
public final class AudioRecorder: @unchecked Sendable {
    private let engine: any AudioCaptureEngine
    private let lock = NSLock()
    private var accumulatedSamples: [Float] = []
    private var _state: AudioRecorderState = .idle
    private let targetSampleRate: Double = 16_000.0
    private var chunkContinuation: AsyncStream<[Float]>.Continuation?
    private var chunkStreamGeneration: UInt64 = 0
    private var chunkBuffer: [Float] = []
    private var chunkSize: Int = 16_000
    private var _emittedChunkCount: Int = 0
    private var interruptionHandler: (@Sendable () -> Void)?

    /// Number of chunks emitted in the current/last recording session.
    /// Compare against a consumer's processed count to measure live lag.
    public var emittedChunkCount: Int {
        lock.withLock { _emittedChunkCount }
    }

    /// Loudness of the last 100 ms of the recording, 0 (silence) to 1 (loud
    /// speech). Read by UI on demand, so the audio thread does no extra work.
    public var inputLevel: Float {
        let recent = lock.withLock { () -> [Float] in
            guard _state == .recording else { return [] }
            return Array(accumulatedSamples.suffix(Int(targetSampleRate / 10)))
        }
        guard !recent.isEmpty else { return 0 }
        let rms = (recent.reduce(0) { $0 + $1 * $1 } / Float(recent.count)).squareRoot()
        guard rms > 0 else { return 0 }
        // Map -50 dBFS (room noise) … -10 dBFS (loud speech) to 0…1.
        return min(max((20 * log10(rms) + 50) / 40, 0), 1)
    }

    /// Creates the per-session chunk stream consumed by live STT engines.
    /// Call before `startRecording()`; the stream finishes on stop (after
    /// flushing any partial chunk), so each dictation gets a fresh stream.
    public func makeChunkStream(chunkSize: Int = 16_000) -> AsyncStream<[Float]> {
        var previous: AsyncStream<[Float]>.Continuation?
        let streamGeneration: UInt64 = lock.withLock {
            previous = chunkContinuation
            chunkContinuation = nil
            chunkStreamGeneration &+= 1
            self.chunkSize = max(1, chunkSize)
            chunkBuffer.removeAll(keepingCapacity: true)
            return chunkStreamGeneration
        }
        previous?.finish()
        return AsyncStream { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.handleChunkConsumerTermination(generation: streamGeneration)
            }
            self.lock.withLock {
                if self.chunkStreamGeneration == streamGeneration {
                    self.chunkContinuation = continuation
                }
            }
        }
    }

    /// Consumer went away mid-recording (loop error/cancel): detach only if
    /// this termination belongs to the currently installed stream generation,
    /// so a delayed `onTermination` from an older stream cannot kill a newer one.
    private func handleChunkConsumerTermination(generation: UInt64) {
        lock.withLock {
            guard chunkStreamGeneration == generation else { return }
            chunkContinuation = nil
            chunkBuffer.removeAll(keepingCapacity: false)
        }
    }

    /// Flushes any partial chunk, then finishes the chunk stream.
    private func flushAndFinishChunkStream() {
        var continuation: AsyncStream<[Float]>.Continuation?
        lock.withLock {
            continuation = chunkContinuation
            chunkContinuation = nil
            if !chunkBuffer.isEmpty {
                continuation?.yield(chunkBuffer)
                chunkBuffer.removeAll(keepingCapacity: false)
                _emittedChunkCount += 1
            }
        }
        // Outside the lock: finishing runs `onTermination`, which takes it.
        continuation?.finish()
    }

    public var state: AudioRecorderState {
        lock.withLock { _state }
    }

    public var isRecording: Bool {
        lock.withLock { _state == .recording }
    }

    public convenience init() {
        self.init(engine: SystemAudioCaptureEngine())
    }

    public init(engine: any AudioCaptureEngine) {
        self.engine = engine
        engine.observeConfigurationChanges { [weak self] in
            self?.reportInterruption()
        }
    }

    /// Called, on an arbitrary thread, when a recording stops capturing
    /// because the input device changed. The recording is still open:
    /// `stopRecording()` returns what was captured.
    public func setInterruptionHandler(_ handler: @escaping @Sendable () -> Void) {
        lock.withLock { interruptionHandler = handler }
    }

    private func reportInterruption() {
        let handler = lock.withLock { _state == .recording ? interruptionHandler : nil }
        handler?()
    }

    deinit {
        stopSilently()
    }

    /// Starts recording audio from the default input device downsampled to 16kHz mono.
    public func startRecording() throws {
        lock.lock()
        guard _state == .idle else {
            lock.unlock()
            throw AudioRecorderError.alreadyRecording
        }
        _state = .starting
        accumulatedSamples.removeAll(keepingCapacity: true)
        chunkBuffer.removeAll(keepingCapacity: true)
        _emittedChunkCount = 0
        lock.unlock()

        var tapInstalled = false
        var didTransitionToRecording = false
        defer {
            if !didTransitionToRecording {
                flushAndFinishChunkStream()
                if tapInstalled {
                    engine.removeTap()
                }
                lock.withLock {
                    _state = .idle
                    accumulatedSamples.removeAll(keepingCapacity: false)
                }
            }
        }

        let hardwareFormat = engine.inputFormat()

        guard hardwareFormat.sampleRate > 0 else {
            throw AudioRecorderError.invalidHardwareFormat
        }

        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw AudioRecorderError.converterInitializationFailed
        }

        guard let converter = AVAudioConverter(from: hardwareFormat, to: targetFormat) else {
            throw AudioRecorderError.converterInitializationFailed
        }

        engine.installTap(bufferSize: 1024, format: hardwareFormat) { [weak self] buffer in
            guard let self else { return }
            guard self.lock.withLock({ self._state == .recording }) else { return }

            let ratio = self.targetSampleRate / hardwareFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 128
            guard let convertedBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
                return
            }

            var hasSuppliedInput = false
            var conversionError: NSError?
            let status = converter.convert(to: convertedBuffer, error: &conversionError) { _, outStatus in
                if hasSuppliedInput {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                hasSuppliedInput = true
                outStatus.pointee = .haveData
                return buffer
            }

            if status != .error, let channelData = convertedBuffer.floatChannelData?[0] {
                let frameCount = Int(convertedBuffer.frameLength)
                let newSamples = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
                self.lock.withLock {
                    guard self._state == .recording else { return }
                    self.accumulatedSamples.append(contentsOf: newSamples)
                    // Yielding under the lock keeps chunks ordered with the
                    // final flush in `stopRecording()`, which may run while
                    // this callback is still in flight. The stream buffers
                    // without bound, so it never blocks the audio thread.
                    if let continuation = self.chunkContinuation {
                        self.chunkBuffer.append(contentsOf: newSamples)
                        while self.chunkBuffer.count >= self.chunkSize {
                            continuation.yield(Array(self.chunkBuffer.prefix(self.chunkSize)))
                            self.chunkBuffer.removeFirst(self.chunkSize)
                            self._emittedChunkCount += 1
                        }
                    }
                }
            }
        }
        tapInstalled = true

        engine.prepare()
        do {
            try engine.start()
            lock.withLock {
                _state = .recording
            }
            didTransitionToRecording = true
        } catch {
            throw AudioRecorderError.engineFailedToStart(error.localizedDescription)
        }
    }

    /// Stops recording and returns the collected in-memory audio packaged as WAV and raw floats.
    public func stopRecording() throws -> AudioRecording {
        lock.lock()
        guard _state == .recording else {
            lock.unlock()
            throw AudioRecorderError.notRecording
        }
        _state = .stopping
        let capturedSamples = accumulatedSamples
        accumulatedSamples.removeAll(keepingCapacity: false)
        lock.unlock()

        teardownCapture()
        flushAndFinishChunkStream()

        let duration = Double(capturedSamples.count) / targetSampleRate
        let wavData = WAVWriter.createWAVData(from: capturedSamples, sampleRate: UInt32(targetSampleRate), channels: 1)

        return AudioRecording(
            wavData: wavData,
            samples: capturedSamples,
            durationSeconds: duration
        )
    }

    private func stopSilently() {
        let shouldStop = lock.withLock { () -> Bool in
            guard _state == .recording else { return false }
            _state = .stopping
            return true
        }
        if shouldStop {
            teardownCapture()
            flushAndFinishChunkStream()
        }
    }

    private func teardownCapture() {
        engine.removeTap()
        engine.stop()
        lock.withLock {
            _state = .idle
        }
    }
}
