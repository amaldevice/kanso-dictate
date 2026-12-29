import AppKit
import Foundation
import KansoCore

/// Thread-safe value container for test synchronization and assertions.
final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Value

    init(_ value: Value) {
        self._value = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&_value)
    }
}

/// `NSPasteboard.withUniqueName()` derives the name from the time, and test
/// processes running in parallel were seen sharing clipboard contents.
func isolatedPasteboard() -> NSPasteboard {
    NSPasteboard(name: NSPasteboard.Name("kanso-test-\(UUID().uuidString)"))
}

/// Never build a test coordinator with the default injector or history store:
/// the defaults press Cmd+V in the developer's frontmost app and write to
/// their real dictation history.
func isolatedInjector() -> TextInjector {
    TextInjector(restoreDelayMs: 10, pasteboard: isolatedPasteboard())
}

func isolatedHistoryStore() -> HistoryStore {
    HistoryStore(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("kanso-test-history-\(UUID().uuidString).json"))
}
