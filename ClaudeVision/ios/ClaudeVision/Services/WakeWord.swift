import Foundation

/// "Hey Walt" gate for always-on listening.
/// Pure (no audio, no UI) so it can be tested on a Mac without a phone.
enum WakeWord {
    enum Match: Equatable {
        case none                 // no wake word: ignore what was heard
        case wakeOnly             // just "Hey Walt": answer "Yeah?" and wait
        case command(String)      // "Hey Walt, what's due today": send the rest
    }

    /// Spellings Apple's recognizer writes for "Walt".
    static let names: Set<String> = ["walt", "walts", "walter", "wolt", "vault", "volt", "default"]
    /// The wake word must be one of the first few words, so a name mid-sentence
    /// ("I told Walt yesterday") doesn't trigger it.
    static let maxLeadingWords = 3

    static func match(_ heard: String) -> Match {
        let words = heard.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for (i, word) in words.prefix(maxLeadingWords + 1).enumerated() {
            let n = normalize(word)
            guard names.contains(n) else { continue }
            let afterGreeting = i > 0 && greetings.contains(normalize(words[i - 1]))
            // "Walt" must open the utterance or follow a greeting ("so um hey Walt").
            // "vault"/"volt" need the greeting, since "vault" alone is a normal word for Saksham.
            let isVaultLike = n == "vault" || n == "volt"   // need a greeting before them
                // "default" is how SFSpeech often hears "Hey Walt"; only counts as the first word
            guard afterGreeting || (i == 0 && !isVaultLike) else { continue }
            let rest = words[(i + 1)...].joined(separator: " ")
                .trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            return rest.isEmpty ? .wakeOnly : .command(rest)
        }
        return .none
    }

    static let greetings: Set<String> = ["hey", "hi", "ok", "okay", "yo", "hello", "a"]

    static func normalize(_ word: String) -> String {
        var w = word.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .punctuationCharacters)
        if w.hasSuffix("'s") { w.removeLast(2) }
        return w
    }
}
