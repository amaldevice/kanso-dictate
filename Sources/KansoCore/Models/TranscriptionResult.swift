import Foundation

/// Represents the completed transcription result from an STT engine.
public struct TranscriptionResult: Sendable, Equatable {
    public let text: String
    public let durationSeconds: Double
    public let engineIdentifier: String
    /// Language the engine reports or was configured to use; nil when unknown.
    public let language: String?
    public let timestamp: Date

    public init(
        text: String,
        durationSeconds: Double,
        engineIdentifier: String,
        language: String? = nil,
        timestamp: Date = Date()
    ) {
        self.text = text
        self.durationSeconds = durationSeconds
        self.engineIdentifier = engineIdentifier
        self.language = language
        self.timestamp = timestamp
    }
}
