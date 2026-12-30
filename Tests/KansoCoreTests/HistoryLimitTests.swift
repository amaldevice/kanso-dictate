import Foundation
import KansoCore

private func record(_ text: String) -> HistoryRecord {
    HistoryRecord(text: text, durationSeconds: 1, engineIdentifier: "test")
}

func runHistoryLimitTests() {
    testHistoryKeepsOnlyTheNewestRecords()
    testHistoryWriteErrorsAreReported()
}

private func testHistoryKeepsOnlyTheNewestRecords() {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    let unlimited = HistoryStore(fileURL: url)
    for i in 1...1001 { unlimited.addRecord(record("\(i)")) }
    assert(unlimited.records.count == 1000, "The default limit is 1,000, got \(unlimited.records.count)")
    assert(unlimited.records.first?.text == "1001" && unlimited.records.last?.text == "2", "The oldest goes first")

    // A file from before the limit is trimmed by the next save, not on load.
    let small = HistoryStore(fileURL: url, maxRecords: 3)
    assert(small.records.count == 1000)
    small.addRecord(record("new"))
    assert(small.records.map(\.text) == ["new", "1001", "1000"], "\(small.records.map(\.text))")
    assert(HistoryStore(fileURL: url).records.map(\.text) == ["new", "1001", "1000"])
    print("✔ History keeps only the newest records")
}

private func testHistoryWriteErrorsAreReported() {
    let good = FileManager.default.temporaryDirectory.appendingPathComponent("history-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: good) }
    let working = HistoryStore(fileURL: good)
    assert(working.addRecord(record("a")) == nil && working.clear() == nil)

    // Nothing can be created below a character device.
    let broken = HistoryStore(fileURL: URL(fileURLWithPath: "/dev/null/history.json"))
    assert(broken.addRecord(record("kept")) != nil, "A failed write must be reported")
    assert(broken.records.map(\.text) == ["kept"], "The record stays available while the app runs")
    assert(broken.clear() != nil)
    print("✔ History write errors are reported")
}
