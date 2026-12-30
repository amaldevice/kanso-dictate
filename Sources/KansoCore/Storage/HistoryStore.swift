import Foundation

/// A single persistent dictation history entry.
public struct HistoryRecord: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let text: String
    public let durationSeconds: Double
    public let engineIdentifier: String
    public let timestamp: Date
    /// True when live insertion delivered only part of the transcript
    /// (stream failure mid-dictation), or the full text was saved to history
    /// without being inserted (focus lost mid-session).
    public let isIncomplete: Bool

    public init(
        id: UUID = UUID(),
        text: String,
        durationSeconds: Double,
        engineIdentifier: String,
        timestamp: Date = Date(),
        isIncomplete: Bool = false
    ) {
        self.id = id
        self.text = text
        self.durationSeconds = durationSeconds
        self.engineIdentifier = engineIdentifier
        self.timestamp = timestamp
        self.isIncomplete = isIncomplete
    }

    // Custom decoding so history files written before `isIncomplete` existed
    // still load (missing key decodes as false — a complete record).
    private enum CodingKeys: String, CodingKey {
        case id, text, durationSeconds, engineIdentifier, timestamp, isIncomplete
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        text = try container.decode(String.self, forKey: .text)
        durationSeconds = try container.decode(Double.self, forKey: .durationSeconds)
        engineIdentifier = try container.decode(String.self, forKey: .engineIdentifier)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        isIncomplete = try container.decodeIfPresent(Bool.self, forKey: .isIncomplete) ?? false
    }
    // Encoding stays compiler-synthesized from the CodingKeys above.
}

/// Thread-safe local file-backed history storage.
public final class HistoryStore: @unchecked Sendable {
    private let fileURL: URL
    private let maxRecords: Int
    private let lock = NSLock()
    private var cachedRecords: [HistoryRecord] = []

    public init(fileURL: URL? = nil, maxRecords: Int = 1_000) {
        self.maxRecords = maxRecords
        if let fileURL = fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let folder = appSupport.appendingPathComponent("KansoDictate", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            self.fileURL = folder.appendingPathComponent("history.json")
        }
        load()
    }

    public var records: [HistoryRecord] {
        lock.withLock { cachedRecords }
    }

    /// Keeps the newest `maxRecords`. Returns why the file could not be
    /// written, if it could not; the record is kept in memory either way.
    @discardableResult
    public func addRecord(_ record: HistoryRecord) -> Error? {
        lock.withLock {
            cachedRecords.insert(record, at: 0) // Newest first
            if cachedRecords.count > maxRecords {
                cachedRecords.removeLast(cachedRecords.count - maxRecords)
            }
            return persistLocked()
        }
    }

    @discardableResult
    public func clear() -> Error? {
        lock.withLock {
            cachedRecords.removeAll()
            return persistLocked()
        }
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        do {
            cachedRecords = try JSONDecoder().decode([HistoryRecord].self, from: Data(contentsOf: fileURL))
        } catch CocoaError.fileReadNoSuchFile {
            // First run: nothing saved yet.
        } catch {
            // The next save would replace the file: keep the unreadable
            // original beside it so the user's history stays recoverable.
            let backup = fileURL.deletingPathExtension()
                .appendingPathExtension("unreadable-\(UUID().uuidString).json")
            try? FileManager.default.moveItem(at: fileURL, to: backup)
            NSLog("KansoDictate: history could not be read; kept as %@", backup.lastPathComponent)
        }
    }

    /// Writes while `lock` is held, so files land in the order changes happened.
    private func persistLocked() -> Error? {
        do {
            try JSONEncoder().encode(cachedRecords).write(to: fileURL, options: .atomic)
            return nil
        } catch {
            NSLog("KansoDictate: history could not be saved: %@", error.localizedDescription)
            return error
        }
    }
}
