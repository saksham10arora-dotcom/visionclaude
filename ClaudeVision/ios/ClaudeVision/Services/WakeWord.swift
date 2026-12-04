import Foundation

/// "Walter" gate for always-on listening.
/// Pure (no audio, no UI) so it can be tested on a Mac without a phone.
enum WakeWord {
    enum Match: Equatable {
        case none                 // no wake word: ignore what was heard
        case wakeOnly             // just "Walter": answer "Yeah?" and wait
        case command(String)      // "Walter, what's due today": send the rest
    }

    /// "Walter" only. "Walt" was dropped: Apple's recognizer kept turning it into
    /// "vault"/"volt"/"default", and those collide with real words he uses.
    static let names: Set<String> = ["walter", "walters"]
    /// "Water" is how the recognizer sometimes writes "Walter". It is a common word,
    /// so it only counts after a greeting ("hey water") or as "Water," opening the sentence.
    static let soundAlikes: Set<String> = ["water"]
    /// The wake word must be one of the first few words, so a name mid-sentence
    /// ("I told Walter yesterday") doesn't trigger it.
    static let maxLeadingWords = 3

    static func match(_ heard: String) -> Match {
        let words = heard.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for (i, word) in words.prefix(maxLeadingWords + 1).enumerated() {
            let n = normalize(word)
            let isName = names.contains(n)
            let isSoundAlike = soundAlikes.contains(n)
            guard isName || isSoundAlike else { continue }
            let afterGreeting = i > 0 && greetings.contains(normalize(words[i - 1]))
            let opensWithComma = i == 0 && word.hasSuffix(",")
            let ok = isName ? (afterGreeting || i == 0) : (afterGreeting || opensWithComma)
            guard ok else { continue }
            let rest = words[(i + 1)...].joined(separator: " ")
                .trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters))
            return rest.isEmpty ? .wakeOnly : .command(rest)
        }
        return .none
    }

    static let greetings: Set<String> = ["hey", "he", "hay", "hi", "ok", "okay", "yo", "hello", "a"]

    static func normalize(_ word: String) -> String {
        var w = word.lowercased().replacingOccurrences(of: "’", with: "'")
            .trimmingCharacters(in: .punctuationCharacters)
        if w.hasSuffix("'s") { w.removeLast(2) }
        return w
    }
}

/// "Walter, camera on/off" is handled on the phone. Pure, so it can be tested on a Mac.
enum CameraCommand: Equatable {
    case on, off, toggle

    static let questionWords: Set<String> = ["what", "whats", "which", "where", "why", "how", "who",
                                             "is", "are", "does", "see", "look", "looking", "tell", "describe"]
    static let onWords: Set<String> = ["on", "start", "open", "enable"]
    static let offWords: Set<String> = ["off", "of", "stop", "close", "disable", "shut"]

    /// nil = not a camera command (send it to Claude).
    static func parse(_ command: String) -> CameraCommand? {
        let words = command.lowercased().replacingOccurrences(of: "'", with: "")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard words.contains("camera"), words.count <= 8,
              words.allSatisfy({ !questionWords.contains($0) }) else { return nil }
        let on = words.contains(where: onWords.contains)
        let off = words.contains(where: offWords.contains)
        if on && !off { return .on }
        if off && !on { return .off }
        return .toggle   // "camera and", "camera" alone: flip it
    }
}
