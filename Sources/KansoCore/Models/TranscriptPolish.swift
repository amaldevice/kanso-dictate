import Foundation

/// Deterministic, conservative cleanup applied to **batch** transcripts
/// before paste (see #44 decision): collapse horizontal whitespace runs
/// (newlines preserved), detach a space before closing punctuation,
/// standalone "i" → "I" (English only), and capitalize the first letter.
/// Nothing else is rewritten — no words are inserted, removed, or re-cased
/// beyond the first letter.
///
/// Applied only on paths whose text has not been inserted yet (batch paste
/// and batch fallback). Live-inserted text is append-only in the target app
/// and is **never** polished retroactively.
public enum TranscriptPolish {
    private static let closingPunctuation: Set<Character> = [
        // Straight quotes are absent on purpose: `say "hi"` opens with one.
        ".", ",", ";", ":", "!", "?", "%", ")", "]", "}", "\u{2019}", "\u{201D}",
    ]

    public static func polish(_ text: String, language: String? = nil) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        // Collapse space/tab runs to one space; drop the space entirely
        // when it directly precedes closing punctuation.
        var result: [Character] = []
        var pendingSpace = false
        for character in trimmed {
            if character == " " || character == "\t" {
                pendingSpace = true
                continue
            }
            if pendingSpace {
                if !closingPunctuation.contains(character) {
                    result.append(" ")
                }
                pendingSpace = false
            }
            result.append(character)
        }

        // Standalone "i" (also "i'…"/"i'…"), including before punctuation
        // or across newlines, reads as the English pronoun in dictation.
        // Other languages ("i" is "and" in Polish, an article in Italian)
        // keep it as spoken, and so does an unknown language.
        let polished = isEnglish(language) ? polishStandaloneI(String(result)) : String(result)

        // Capitalize the first letter only; existing casing elsewhere stands.
        if let first = polished.first, first.isLetter, first.isLowercase {
            return first.uppercased() + String(polished.dropFirst())
        }
        return polished
    }

    /// Accepts "en", regional forms ("en-US", "en_us"), and the full name
    /// "english" that verbose_json responses use. Matches the primary subtag
    /// exactly, so "enx" or "e" do not count.
    static func isEnglish(_ language: String?) -> Bool {
        guard let language else { return false }
        let normalized = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "english" { return true }
        let primary = normalized.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        return primary == "en"
    }

    private static func polishStandaloneI(_ text: String) -> String {
        var output = ""
        var word = ""

        func flushWord() {
            guard !word.isEmpty else { return }
            output += polishedWord(word)
            word = ""
        }

        for character in text {
            if character.isWhitespace {
                flushWord()
                output.append(character)
            } else {
                word.append(character)
            }
        }
        flushWord()
        return output
    }

    private static func polishedWord(_ word: String) -> String {
        var core = word
        var suffix = ""
        while let last = core.last, ".,;:!?".contains(last) {
            suffix = String(last) + suffix
            core.removeLast()
        }
        if core.lowercased() == "i" {
            return "I" + suffix
        }
        if core.lowercased().hasPrefix("i'") || core.lowercased().hasPrefix("i\u{2019}") {
            return "I" + String(core.dropFirst()) + suffix
        }
        return word
    }
}
