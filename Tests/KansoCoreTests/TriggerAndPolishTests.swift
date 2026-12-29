import Foundation
import KansoCore

func runTriggerAndPolishTests() {
    testTriggerModeDefaultsAndRoundTrip()
    testHoldModeDecisions()
    testToggleModeDecisions()
    testToggleDebounce()
    testTranscriptPolish()
    testPolishStandaloneIFollowsLanguage()
    print("✔ Trigger mode decisions, debounce, and transcript polish verified")
}

private func testTriggerModeDefaultsAndRoundTrip() {
    let suiteName = "test.trigger.mode.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    assert(PTTTriggerMode.load(defaults: defaults) == .hold, "Default trigger mode must be hold")
    PTTTriggerMode.toggle.save(defaults: defaults)
    assert(PTTTriggerMode.load(defaults: defaults) == .toggle, "Toggle mode must round-trip")
    assert(PTTTriggerMode.hold.rawValue == "hold")
    assert(PTTTriggerMode.toggle.rawValue == "toggle")
    assert(PTTTriggerMode(rawValue: "bogus") == nil)
}

private func testHoldModeDecisions() {
    let now = Date()
    // Key down starts unless already recording.
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .idle, now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .recording, now: now, lastToggleAt: nil) == .ignore)
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .transcribing, now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .inserting, now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .error("x"), now: now, lastToggleAt: nil) == .startDictation)
    // Key up stops only an active recording.
    assert(resolveTriggerAction(event: .keyUp, mode: .hold, state: .recording, now: now, lastToggleAt: nil) == .stopDictation)
    assert(resolveTriggerAction(event: .keyUp, mode: .hold, state: .idle, now: now, lastToggleAt: nil) == .ignore)
    assert(resolveTriggerAction(event: .keyUp, mode: .hold, state: .transcribing, now: now, lastToggleAt: nil) == .ignore)
    assert(resolveTriggerAction(event: .keyUp, mode: .hold, state: .error("x"), now: now, lastToggleAt: nil) == .ignore)
}

private func testToggleModeDecisions() {
    let now = Date()
    // Tap (key down) toggles; key up never does anything in toggle mode.
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .idle, now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .recording, now: now, lastToggleAt: nil) == .stopDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .error("x"), now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyUp, mode: .toggle, state: .recording, now: now, lastToggleAt: nil) == .ignore)
    assert(resolveTriggerAction(event: .keyUp, mode: .toggle, state: .idle, now: now, lastToggleAt: nil) == .ignore)
    // Tap while a previous cycle is still delivering starts a new cycle
    // (supersede semantics match hold mode; generation guards protect state).
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .transcribing, now: now, lastToggleAt: nil) == .startDictation)
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .inserting, now: now, lastToggleAt: nil) == .startDictation)
}

private func testToggleDebounce() {
    let start = Date(timeIntervalSince1970: 1_000)
    let withinWindow = start.addingTimeInterval(0.1)
    let afterWindow = start.addingTimeInterval(0.3)

    // A second toggle inside the debounce window is ignored in either state.
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .recording, now: withinWindow, lastToggleAt: start) == .ignore)
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .idle, now: withinWindow, lastToggleAt: start) == .ignore)
    // After the window, toggling works again.
    assert(resolveTriggerAction(event: .keyDown, mode: .toggle, state: .recording, now: afterWindow, lastToggleAt: start) == .stopDictation)
    // Debounce never applies in hold mode.
    assert(resolveTriggerAction(event: .keyDown, mode: .hold, state: .idle, now: withinWindow, lastToggleAt: start) == .startDictation)
    assert(resolveTriggerAction(event: .keyUp, mode: .hold, state: .recording, now: withinWindow, lastToggleAt: start) == .stopDictation)
}

private func testPolishStandaloneIFollowsLanguage() {
    assert(TranscriptPolish.polish("hello i think", language: "en") == "Hello I think", "English must capitalize standalone i")
    assert(TranscriptPolish.polish("hello i think", language: "en-US") == "Hello I think", "Regional en-US must count as English")
    assert(TranscriptPolish.polish("hello i think", language: "en_us") == "Hello I think", "en_us must count as English")
    assert(TranscriptPolish.polish("hello i think", language: "English") == "Hello I think", "Full name english must count, case-insensitively")
    assert(TranscriptPolish.polish("hello i think", language: " EN ") == "Hello I think", "Language is trimmed and case-insensitive")
    assert(TranscriptPolish.polish("hello i think", language: "enx") == "Hello i think", "A loose prefix such as enx must not count as English")
    assert(TranscriptPolish.polish("hello i think", language: "e") == "Hello i think", "A bare e must not count as English")
    assert(TranscriptPolish.polish("hello i think", language: "pl") == "Hello i think", "Polish keeps standalone i")
    assert(TranscriptPolish.polish("hello i think", language: "it") == "Hello i think", "Italian keeps standalone i")
    assert(TranscriptPolish.polish("hello i think", language: nil) == "Hello i think", "Unknown language keeps standalone i")
    assert(TranscriptPolish.polish("hello i'm here", language: "pl") == "Hello i'm here", "Contractions are gated by language too")
    assert(TranscriptPolish.polish("hello i'm here", language: "en") == "Hello I'm here", "Contractions still capitalize for English")
    assert(TranscriptPolish.polish("hello world .", language: "pl") == "Hello world.", "Other polish rules still apply for every language")
}

private func testTranscriptPolish() {
    // Conservative deterministic cleanup (batch path only):
    // collapse horizontal whitespace, detach space before punctuation,
    // standalone "i" -> "I", capitalize first letter, trim ends.
    assert(TranscriptPolish.polish("") == "")
    assert(TranscriptPolish.polish("hello world") == "Hello world")
    assert(TranscriptPolish.polish("  hello   world  ") == "Hello world")
    assert(TranscriptPolish.polish("hello\t\tworld .") == "Hello world.")
    assert(TranscriptPolish.polish("hello , world") == "Hello, world")
    assert(TranscriptPolish.polish("is this 100 % sure ?") == "Is this 100% sure?")
    assert(TranscriptPolish.polish("i think i'm done", language: "en") == "I think I'm done")
    assert(TranscriptPolish.polish("Hello World") == "Hello World", "Existing casing must be preserved")
    assert(TranscriptPolish.polish("eBay listing") == "EBay listing", "Only the first letter is touched")
    assert(TranscriptPolish.polish("hello\nworld") == "Hello\nworld", "Newlines are preserved; only the first letter capitalizes")
    assert(TranscriptPolish.polish("well i said i.", language: "en") == "Well I said I.", "Standalone i before punctuation or newline also capitalizes")
    assert(TranscriptPolish.polish("hello\ni think", language: "en") == "Hello\nI think")
    assert(TranscriptPolish.polish("i\u{2019}m sure", language: "en") == "I\u{2019}m sure", "Curly-apostrophe contraction capitalizes")
    assert(TranscriptPolish.polish("open the bracket ) now") == "Open the bracket) now", "Space before closing bracket is detached")
    assert(TranscriptPolish.polish("already.") == "Already.")
    // No space insertion, no word invention: untouched otherwise.
    assert(TranscriptPolish.polish("hello,world") == "Hello,world")
    assert(TranscriptPolish.polish("123 numbers first") == "123 numbers first")
}
