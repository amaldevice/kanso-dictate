import Foundation
import KansoCore

// #99: batch engines report the language of their transcript so polish can
// decide on "i" capitalisation. Responses are replayed through the shared
// StubURLProtocol; no network or real API keys.

func runLanguageReportingTests() async throws {
    try await testOpenAICompatibleVerboseJSONReportsLanguage()
    print("✔ OpenAI-compatible verbose_json language reported verified")
    try await testOpenAICompatibleFallsBackToRequestedLanguage()
    print("✔ OpenAI-compatible requested language fallback verified")
    try await testOpenAICompatibleJSONFormatLeavesLanguageUnknown()
    print("✔ OpenAI-compatible json-format response leaves language unknown verified")
    try await testDeepgramMultiReportsDetectedLanguage()
    print("✔ Deepgram multi-language detected language verified")
    try await testElevenLabsReportsLanguageCode()
    print("✔ ElevenLabs language_code (ISO 639-3 eng mapped to en) verified")
}

private func stubSession(responseBody: String) -> URLSession {
    StubURLProtocol.requestHandler = { request in
        (
            HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
            Data(responseBody.utf8)
        )
    }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

private func testOpenAICompatibleVerboseJSONReportsLanguage() async throws {
    let engine = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(apiKey: "test-key", model: "whisper-1"),
        session: stubSession(responseBody: #"{"text":"Hi there","language":"english","duration":1.5}"#)
    )
    let result = try await engine.transcribe(audioData: Data([1, 2, 3, 4]), language: nil, prompt: nil)
    assert(result.language == "english", "verbose_json language must be reported, got \(String(describing: result.language))")
}

private func testOpenAICompatibleFallsBackToRequestedLanguage() async throws {
    let engine = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(apiKey: "test-key", model: "whisper-1"),
        session: stubSession(responseBody: #"{"text":"Witaj","duration":1.0}"#)
    )
    let result = try await engine.transcribe(audioData: Data([1, 2, 3, 4]), language: "pl", prompt: nil)
    assert(result.language == "pl", "Without a response language the requested one must stand, got \(String(describing: result.language))")
}

private func testOpenAICompatibleJSONFormatLeavesLanguageUnknown() async throws {
    let engine = OpenAICompatibleSTTEngine(
        config: OpenAICompatibleConfig(apiKey: "test-key", model: "gpt-4o-transcribe"),
        session: stubSession(responseBody: #"{"text":"hi there"}"#)
    )
    let result = try await engine.transcribe(audioData: Data([1, 2, 3, 4]), language: nil, prompt: nil)
    assert(result.language == nil, "json response with no language and no requested language must stay nil")
}

private func testDeepgramMultiReportsDetectedLanguage() async throws {
    let body = #"{"metadata":{"duration":2.0},"results":{"channels":[{"alternatives":[{"transcript":"ciao a tutti","languages":["it"]}]}]}}"#
    let engine = DeepgramSTTEngine(
        config: DeepgramSTTConfig(apiKey: "test-key"),
        session: stubSession(responseBody: body)
    )
    let result = try await engine.transcribe(audioData: Data([1, 2, 3, 4]), language: nil, prompt: nil)
    assert(result.language == "it", "language=multi languages[0] must be reported, got \(String(describing: result.language))")
}

private func testElevenLabsReportsLanguageCode() async throws {
    let english = ElevenLabsSTTEngine(
        config: ElevenLabsSTTConfig(apiKey: "test-key"),
        session: stubSession(responseBody: #"{"text":"hello","language_code":"eng","language_probability":0.98}"#)
    )
    let englishResult = try await english.transcribe(audioData: Data([1, 2, 3, 4]), language: nil, prompt: nil)
    assert(englishResult.language == "en", "ISO 639-3 eng must map to en, got \(String(describing: englishResult.language))")

    let italian = ElevenLabsSTTEngine(
        config: ElevenLabsSTTConfig(apiKey: "test-key"),
        session: stubSession(responseBody: #"{"text":"ciao","language_code":"ita","language_probability":0.9}"#)
    )
    let italianResult = try await italian.transcribe(audioData: Data([1, 2, 3, 4]), language: nil, prompt: nil)
    assert(italianResult.language == "ita", "Non-English codes pass through, got \(String(describing: italianResult.language))")
}
