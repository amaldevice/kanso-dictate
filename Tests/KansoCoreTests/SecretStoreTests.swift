import Foundation
import KansoCore

// Secrets here only ever live in InMemorySecretStore or a fresh UserDefaults
// suite. Nothing in this file reaches the Keychain or UserDefaults.standard.

/// Every operation throws.
private final class FailingSecretStore: SecretStore, @unchecked Sendable {
    struct Failure: Error {}

    func read(account: String) throws -> String? { throw Failure() }
    func write(_ value: String, account: String) throws { throw Failure() }
    func delete(account: String) throws { throw Failure() }
}

/// Reads succeed but find nothing, and every write throws.
private final class WriteFailingSecretStore: SecretStore, @unchecked Sendable {
    struct Failure: Error {}

    func read(account: String) throws -> String? { nil }
    func write(_ value: String, account: String) throws { throw Failure() }
    func delete(account: String) throws { throw Failure() }
}

/// Accepts writes but hands back a different value on read.
private final class MismatchingSecretStore: SecretStore, @unchecked Sendable {
    private let inner = InMemorySecretStore()

    func read(account: String) throws -> String? {
        try inner.read(account: account).map { $0 + "-altered" }
    }
    func write(_ value: String, account: String) throws { try inner.write(value, account: account) }
    func delete(account: String) throws { try inner.delete(account: account) }
}

/// Counts writes that reach the underlying store.
private final class CountingSecretStore: SecretStore, @unchecked Sendable {
    private let inner = InMemorySecretStore()
    private let lock = NSLock()
    private var writeCount = 0

    var writes: Int { lock.withLock { writeCount } }

    func read(account: String) throws -> String? { try inner.read(account: account) }
    func write(_ value: String, account: String) throws {
        lock.withLock { writeCount += 1 }
        try inner.write(value, account: account)
    }
    func delete(account: String) throws { try inner.delete(account: account) }
}

/// Holds a key but refuses to hand it out, like a denied Keychain prompt.
private final class ReadDeniedSecretStore: SecretStore, @unchecked Sendable {
    struct Denied: Error {}
    let inner = InMemorySecretStore()
    private(set) var reads = 0

    func read(account: String) throws -> String? {
        reads += 1
        throw Denied()
    }
    func write(_ value: String, account: String) throws { try inner.write(value, account: account) }
    func delete(account: String) throws { try inner.delete(account: account) }
}

private func makeSecretTestDefaults() -> (defaults: UserDefaults, suite: String) {
    let suite = "kanso.secrets.test.\(UUID().uuidString)"
    return (UserDefaults(suiteName: suite)!, suite)
}

private func runSecretStoreContractTests() {
    let store = InMemorySecretStore()
    assert(try! store.read(account: "stt_api_key") == nil, "Absent account must read as nil")

    try! store.write("first", account: "stt_api_key")
    assert(try! store.read(account: "stt_api_key") == "first", "Written value must read back")
    try! store.write("second", account: "stt_api_key")
    assert(try! store.read(account: "stt_api_key") == "second", "Overwrite must replace the value")

    try! store.write("other", account: "gemini_api_key")
    assert(try! store.read(account: "stt_api_key") == "second", "Accounts must be isolated")

    try! store.delete(account: "stt_api_key")
    assert(try! store.read(account: "stt_api_key") == nil, "Delete must remove the value")
    try! store.delete(account: "stt_api_key")
    assert(try! store.read(account: "stt_api_key") == nil, "Deleting an absent account must succeed")
}

private func runEmptyValueDeletesTests() {
    let store = InMemorySecretStore()
    try! store.write("present", account: "revai_api_key")
    try! store.write("", account: "revai_api_key")
    assert(try! store.read(account: "revai_api_key") == nil, "Writing an empty value must delete the item")

    let cached = CachedSecretStore(InMemorySecretStore())
    try! cached.write("present", account: "revai_api_key")
    try! cached.write("", account: "revai_api_key")
    assert(try! cached.read(account: "revai_api_key") == nil, "Cached store must treat an empty write as a delete")
}

private func runCachedStoreTests() {
    let base = CountingSecretStore()
    let cached = CachedSecretStore(base)
    try! cached.write("key-1", account: "stt_api_key")
    try! cached.write("key-1", account: "stt_api_key")
    assert(base.writes == 1, "An unchanged value must not be written again, got \(base.writes) writes")
    try! cached.write("key-2", account: "stt_api_key")
    assert(base.writes == 2, "A changed value must be written, got \(base.writes) writes")
    assert(try! cached.read(account: "stt_api_key") == "key-2", "Cached read must return the latest value")

    // A failed write is thrown and not cached, so the next write retries it.
    let flaky = CachedSecretStore(WriteFailingSecretStore())
    var threw = false
    do { try flaky.write("key-3", account: "stt_api_key") } catch { threw = true }
    assert(threw, "A failed write must be thrown, not swallowed")

    // Settings shows an unreadable key as an empty field and saves every
    // field on any change: that must neither delete the key nor prompt again.
    let denied = ReadDeniedSecretStore()
    try! denied.inner.write("precious", account: "stt_api_key")
    let guarded = CachedSecretStore(denied)
    for _ in 0..<3 {
        do {
            _ = try guarded.read(account: "stt_api_key")
            assertionFailure("A denied read must throw")
        } catch {}
    }
    assert(denied.reads == 1, "A denied read must not be repeated, got \(denied.reads)")
    threw = false
    do { try guarded.write("", account: "stt_api_key") } catch { threw = true }
    assert(threw, "Saving an unreadable key as empty must be reported")
    assert(try! denied.inner.read(account: "stt_api_key") == "precious", "An unreadable key must not be deleted")

    // A newly typed key replaces it, and can then be cleared normally.
    try! guarded.write("replacement", account: "stt_api_key")
    assert(try! guarded.read(account: "stt_api_key") == "replacement")
    try! guarded.write("", account: "stt_api_key")
    assert(try! denied.inner.read(account: "stt_api_key") == nil, "A key the user can see must be clearable")
}

private func runSecretMigrationTests() {
    // Success: values move into the store and leave UserDefaults; other
    // preferences stay put.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gsk-legacy", forKey: "stt_api_key")
        defaults.set("rev-legacy", forKey: "revai_api_key")
        defaults.set("whisper-large-v3-turbo", forKey: "stt_model")
        let store = InMemorySecretStore()

        let failures = SecretMigration.run(defaults: defaults, secrets: store)
        assert(failures.isEmpty, "Migration must succeed, got \(failures.keys.sorted())")
        assert(try! store.read(account: "stt_api_key") == "gsk-legacy", "Migrated key must be in the store")
        assert(try! store.read(account: "revai_api_key") == "rev-legacy", "Migrated Rev.ai token must be in the store")
        assert(defaults.string(forKey: "stt_api_key") == nil, "Migrated key must leave UserDefaults")
        assert(defaults.string(forKey: "revai_api_key") == nil, "Migrated token must leave UserDefaults")
        assert(defaults.string(forKey: "stt_model") == "whisper-large-v3-turbo", "Non-secret settings must stay in UserDefaults")
    }

    // Write fails: the UserDefaults value stays, and the factory keeps using it.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gsk-legacy", forKey: "stt_api_key")
        defaults.set("https://api.groq.com/openai/v1", forKey: "stt_base_url")

        let failures = SecretMigration.run(defaults: defaults, secrets: WriteFailingSecretStore())
        assert(failures["stt_api_key"] != nil, "A failed write must be reported for its account")
        assert(defaults.string(forKey: "stt_api_key") == "gsk-legacy", "A failed write must keep the UserDefaults value")

        defaults.set(STTProviderMode.remote.rawValue, forKey: "stt_provider_mode")
        let engine = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: WriteFailingSecretStore())
        assert(
            (engine as? OpenAICompatibleSTTEngine)?.config.apiKey == "gsk-legacy",
            "Engine must keep using the UserDefaults key when the Keychain write fails"
        )
    }

    // Read-back mismatch: the copy is not trusted, so UserDefaults keeps it.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gsk-legacy", forKey: "stt_api_key")

        let failures = SecretMigration.run(defaults: defaults, secrets: MismatchingSecretStore())
        assert(failures["stt_api_key"] as? SecretStoreError == .readBackMismatch, "A mismatched read-back must be reported")
        assert(defaults.string(forKey: "stt_api_key") == "gsk-legacy", "A mismatched read-back must keep the UserDefaults value")
    }

    // Keychain read fails: nothing is written, nothing is removed.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gsk-legacy", forKey: "stt_api_key")

        let failures = SecretMigration.run(defaults: defaults, secrets: FailingSecretStore())
        assert(failures["stt_api_key"] != nil, "A failed Keychain read must be reported")
        assert(defaults.string(forKey: "stt_api_key") == "gsk-legacy", "A failed Keychain read must keep the UserDefaults value")
    }

    // An existing Keychain value wins over a stale UserDefaults copy.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("stale-legacy", forKey: "stt_api_key")
        let store = InMemorySecretStore()
        try! store.write("kept-in-keychain", account: "stt_api_key")

        let failures = SecretMigration.run(defaults: defaults, secrets: store)
        assert(failures.isEmpty, "An existing Keychain value must not count as a failure")
        assert(try! store.read(account: "stt_api_key") == "kept-in-keychain", "The Keychain value must win over the stale copy")
        assert(defaults.string(forKey: "stt_api_key") == nil, "The stale UserDefaults copy must be removed")
    }

    // Idempotent: a second run changes nothing.
    do {
        let (defaults, suite) = makeSecretTestDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("gsk-legacy", forKey: "stt_api_key")
        let store = InMemorySecretStore()
        _ = SecretMigration.run(defaults: defaults, secrets: store)
        let second = SecretMigration.run(defaults: defaults, secrets: store)
        assert(second.isEmpty, "A repeated migration must report no failures")
        assert(try! store.read(account: "stt_api_key") == "gsk-legacy", "A repeated migration must keep the stored key")
        assert(defaults.string(forKey: "stt_api_key") == nil, "A repeated migration must leave UserDefaults empty")
    }
}

private func runSecretFactoryTests() {
    let (defaults, suite) = makeSecretTestDefaults()
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(STTProviderMode.remote.rawValue, forKey: "stt_provider_mode")
    defaults.set("gsk-legacy", forKey: "stt_api_key")
    let store = InMemorySecretStore()
    try! store.write("gsk-from-store", account: "stt_api_key")

    let engine = DictationCoordinator.makeEngineFromPreferences(defaults: defaults, secrets: store) as? OpenAICompatibleSTTEngine
    assert(engine?.config.apiKey == "gsk-from-store", "Factory must use the key from the secret store, got \(engine?.config.apiKey ?? "nil")")

    let geminiDefaults = makeSecretTestDefaults()
    defer { geminiDefaults.defaults.removePersistentDomain(forName: geminiDefaults.suite) }
    geminiDefaults.defaults.set(STTProviderMode.gemini.rawValue, forKey: "stt_provider_mode")
    try! store.write("AIza-from-store", account: "gemini_api_key")
    let gemini = DictationCoordinator.makeEngineFromPreferences(defaults: geminiDefaults.defaults, secrets: store) as? GeminiSTTEngine
    assert(gemini?.config.apiKey == "AIza-from-store", "Gemini factory must use the key from the secret store")
}

private func runGeminiKeyPlacementTests() {
    let engine = GeminiSTTEngine(config: GeminiSTTConfig(apiKey: "AIza-placement-test"))

    let batch = try! engine.buildRequest(audioData: Data([1, 2, 3]), language: nil, prompt: nil)
    assert(
        batch.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-placement-test",
        "Batch request must carry the key in x-goog-api-key"
    )
    let batchURL = batch.url?.absoluteString ?? ""
    assert(!batchURL.contains("key="), "Batch URL must not carry a key query, got \(batchURL)")
    assert(!batchURL.contains("AIza-placement-test"), "Batch URL must not contain the key value")

    let live = try! engine.buildLiveRequest(language: nil)
    assert(
        live.value(forHTTPHeaderField: "x-goog-api-key") == "AIza-placement-test",
        "Live request must carry the key in x-goog-api-key"
    )
    let liveURL = live.url?.absoluteString ?? ""
    assert(!liveURL.contains("key="), "Live URL must not carry a key query, got \(liveURL)")
    assert(!liveURL.contains("AIza-placement-test"), "Live URL must not contain the key value")
}

func runSecretStoreTests() {
    runSecretStoreContractTests()
    runEmptyValueDeletesTests()
    runCachedStoreTests()
    runSecretMigrationTests()
    runSecretFactoryTests()
    runGeminiKeyPlacementTests()
}
