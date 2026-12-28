import Foundation

/// The text rules applied to references and every engine's output alike:
/// lowercase, no accents, and everything but letters and digits separates words.
func normalizedWords(_ text: String) -> [String] {
    text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        .lowercased()
        .split { !$0.isLetter && !$0.isNumber }
        .map(String.init)
}

/// Fewest word substitutions, insertions and deletions between the two.
func wordErrors(reference: [String], output: [String]) -> Int {
    var row = Array(0...output.count)
    for (i, word) in reference.enumerated() {
        var diagonal = row[0]
        row[0] = i + 1
        for j in output.indices {
            let above = row[j + 1]
            row[j + 1] = min(above + 1, row[j] + 1, diagonal + (word == output[j] ? 0 : 1))
            diagonal = above
        }
    }
    return row[output.count]
}

/// How many of the keywords spoken in `reference` appear in `output`.
func keywordHits(_ keywords: [String], reference: [String], output: [String]) -> (found: Int, spoken: Int) {
    func contains(_ words: [String], _ phrase: [String]) -> Bool {
        words.indices.contains { words[$0...].starts(with: phrase) }
    }
    let spoken = keywords.map(normalizedWords).filter { !$0.isEmpty && contains(reference, $0) }
    return (spoken.filter { contains(output, $0) }.count, spoken.count)
}

/// Runs before every benchmark: wrong scoring would silently pick a wrong model.
func checkScoring() {
    func errors(_ a: String, _ b: String) -> Int {
        wordErrors(reference: normalizedWords(a), output: normalizedWords(b))
    }
    precondition(errors("Anak-anak bermain, di café.", "anak anak bermain di cafe") == 0)
    precondition(errors("satu dua tiga", "") == 3)
    precondition(errors("", "satu dua") == 2)
    precondition(errors("a b c d", "a x c") == 2)
    precondition(errors("a b c", "z a b c") == 1)
    let hits = keywordHits(["GitHub", "Pull Request", "Figma"], reference: normalizedWords("pull request di GitHub"),
                           output: normalizedWords("pull request di git hub"))
    precondition(hits == (1, 2))
}
