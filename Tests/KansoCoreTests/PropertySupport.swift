import Foundation

/// Deterministic generator (SplitMix64) so every property failure is
/// reproducible from the seed it prints.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func bool() -> Bool { Bool.random(using: &self) }
    mutating func pick<T>(_ items: [T]) -> T { items.randomElement(using: &self)! }
    mutating func string(from alphabet: [String], length: ClosedRange<Int>) -> String {
        (0..<int(length)).map { _ in pick(alphabet) }.joined()
    }
}

struct PropertyFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func require(_ condition: Bool, _ message: @autoclosure () -> String) throws {
    if !condition { throw PropertyFailure(message()) }
}

/// Collects property results so one run reports every broken property, not
/// just the first (plain `assert` traps immediately).
@MainActor
enum Properties {
    private(set) static var failures: [String] = []
    /// Override with KANSO_PROPERTY_SEED to explore other cases.
    static let baseSeed = ProcessInfo.processInfo.environment["KANSO_PROPERTY_SEED"].flatMap(UInt64.init) ?? 20_261_222

    static func check(
        _ name: String,
        cases: Int = 300,
        _ body: @MainActor (inout SeededGenerator) async throws -> Void
    ) async {
        for index in 0..<cases {
            let seed = baseSeed &+ UInt64(index)
            var generator = SeededGenerator(seed: seed)
            do {
                try await body(&generator)
            } catch {
                failures.append(name)
                print("✘ \(name)\n    case \(index), KANSO_PROPERTY_SEED=\(seed): \(error)")
                return
            }
        }
        print("✔ property: \(name) (\(cases) cases)")
    }

    static func finish() {
        guard !failures.isEmpty else { return }
        print("\(failures.count) propert\(failures.count == 1 ? "y" : "ies") failed.")
        exit(1)
    }
}

/// Polls until `condition` holds; false after `timeout` seconds.
@MainActor
func eventually(timeout: TimeInterval = 3, _ condition: @MainActor () async -> Bool) async -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    while ProcessInfo.processInfo.systemUptime < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 2_000_000)
    }
    return await condition()
}
