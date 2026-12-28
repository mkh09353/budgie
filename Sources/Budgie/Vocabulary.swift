import AppKit

/// One word or name Budgie should always write the user's way, plus the ways
/// the speech models tend to mishear it.
struct VocabularyEntry: Codable, Identifiable, Equatable {
    var id = UUID()
    /// Written exactly like this wherever it's recognised, e.g. "Claude Code".
    var term: String
    /// Spellings that always become `term`, e.g. "claude cog". Whole words,
    /// case ignored.
    var heardAs: [String] = []
}

/// Rewrites a transcript so the user's vocabulary comes out spelled right.
///
/// Speech models know nothing of the vocabulary, so this works on the text
/// they return. For each entry, in order of strength:
///
/// 1. **Heard as**: a listed misspelling is replaced by the term.
/// 2. **Same word, other spelling**: the term written in other case, split
///    into words or hyphenated ("claude code", "code x", "Med-sender").
/// 3. **Sounds alike**: one word the spell checker doesn't know that sounds
///    like a one-word term and is a letter or two off ("ruma" for "Ruhma",
///    "medsunder" for "Medsender"), or two or three words that run together
///    into one letter off a long term ("med sunder"). Real words ("codes",
///    "clause") are never changed this way: a text can't tell whether they
///    were said on purpose.
///
/// Words inside URLs, paths and email addresses are left alone.
struct VocabularyCorrector {
    private let entries: [Compiled]
    private let isKnownWord: (String) -> Bool

    /// `isKnownWord` says whether a lowercase word is ordinary English; such
    /// words are never sound-alike matches.
    init(entries: [VocabularyEntry], isKnownWord: @escaping (String) -> Bool = SpellCheck.isKnownWord) {
        self.entries = entries.compactMap(Compiled.init)
        self.isKnownWord = isKnownWord
    }

    var isEmpty: Bool { entries.isEmpty }

    func apply(to text: String) -> String {
        guard !entries.isEmpty, !text.isEmpty else { return text }
        let tokens = Token.scan(text)
        guard !tokens.isEmpty else { return text }

        var output = ""
        var cursor = text.startIndex
        var index = 0
        while index < tokens.count {
            guard let match = bestMatch(at: index, in: tokens, text: text) else {
                index += 1
                continue
            }
            let first = tokens[index], last = tokens[index + match.length - 1]
            output += text[cursor..<first.range.lowerBound]
            output += match.replacement + last.suffix
            cursor = last.range.upperBound
            index += match.length
        }
        output += text[cursor...]
        return output
    }

    // MARK: - Matching

    private enum Strength: Int, Comparable {
        case soundsAlike, sameWord, heardAs
        static func < (a: Strength, b: Strength) -> Bool { a.rawValue < b.rawValue }
    }

    private struct Match {
        let length: Int
        let strength: Strength
        let replacement: String
    }

    /// The best match starting at `start`. A sounds-alike match only wins
    /// where nothing surer applies, so it can't swallow the word after an
    /// exact one. Otherwise the longest wins, then the strongest, then the
    /// earliest entry.
    private func bestMatch(at start: Int, in tokens: [Token], text: String) -> Match? {
        let window = Self.window(from: start, in: tokens, text: text, limit: Compiled.maxWindow)
        guard !window.isEmpty else { return nil }

        var best: Match?
        func rank(_ m: Match) -> (Int, Int, Int) {
            (m.strength == .soundsAlike ? 0 : 1, m.length, m.strength.rawValue)
        }
        func consider(_ length: Int, _ strength: Strength, _ entry: Compiled) {
            let candidate = Match(length: length, strength: strength, replacement: entry.term)
            if let current = best, rank(current) >= rank(candidate) { return }
            best = candidate
        }

        for entry in entries {
            for phrase in entry.heardAs where phrase.count <= window.count {
                if Array(window.prefix(phrase.count).map(\.key)) == phrase {
                    consider(phrase.count, .heardAs, entry)
                }
            }
            guard entry.autoMatch else { continue }
            for length in 1...min(window.count, entry.words.count + 2) {
                let slice = window.prefix(length)
                if slice.map(\.key) == entry.words || slice.map(\.key).joined() == entry.joined {
                    consider(length, .sameWord, entry)
                } else if soundsAlike(Array(slice), entry) {
                    consider(length, .soundsAlike, entry)
                }
            }
        }
        // A word that is already some term's exact spelling stays put.
        if let match = best, match.strength == .soundsAlike, match.length == 1,
           entries.contains(where: { $0.joined == window[0].key }) {
            return nil
        }
        return best
    }

    private func soundsAlike(_ slice: [Token], _ entry: Compiled) -> Bool {
        guard entry.words.count == 1, let termSound = entry.sound.first else { return false }
        let joined = slice.map(\.key).joined()
        let sound = Phonetic.key(joined)
        guard let first = sound.first, first == termSound,
              abs(joined.count - entry.joined.count) <= 2 else { return false }
        let distance = Phonetic.distance(sound, entry.sound)

        if slice.count == 1 {
            let word = slice[0].key
            guard word.count >= 3, !isKnownWord(word) else { return false }
            return distance <= Self.allowedEdits(forLength: entry.sound.count)
        }
        // Several words running together into a long term ("med sunder").
        return entry.sound.count >= 8 && distance <= 1
            && abs(joined.count - entry.joined.count) <= 1
            && slice.allSatisfy { $0.key.count >= 2 }
    }

    /// How far a word's sound may be from a one-word term's. Short names must
    /// sound the same, so "Roma" never becomes "Ruhma".
    static func allowedEdits(forLength length: Int) -> Int {
        switch length {
        case ..<6: return 0
        case 6...7: return 1
        default: return 2
        }
    }

    /// Up to `limit` tokens from `start` that read as one run of words: only
    /// spaces or a hyphen between them, no possessive before the last.
    private static func window(from start: Int, in tokens: [Token], text: String, limit: Int) -> [Token] {
        guard !tokens[start].protected else { return [] }
        var run = [tokens[start]]
        var index = start + 1
        while run.count < limit, index < tokens.count {
            let previous = tokens[index - 1], next = tokens[index]
            guard previous.suffix.isEmpty, !next.protected else { break }
            let gap = text[previous.range.upperBound..<next.range.lowerBound]
            let hyphens = gap.filter { $0 == "-" }.count
            guard !gap.isEmpty, hyphens <= 1,
                  gap.allSatisfy({ $0 == " " || $0 == "\t" || $0 == "-" }) else { break }
            run.append(next)
            index += 1
        }
        return run
    }

    // MARK: - Compiled entries

    private struct Compiled {
        static let maxWindow = 6

        let term: String
        /// The term's words, normalised.
        let words: [String]
        let joined: String
        let sound: [Character]
        let heardAs: [[String]]
        /// Only word-like terms get the automatic rules; anything else
        /// ("max@example.com") is replaced from its Heard as list alone.
        let autoMatch: Bool

        init?(_ entry: VocabularyEntry) {
            let term = entry.term.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { return nil }
            self.term = term
            words = Token.scan(term).map(\.fullKey)
            joined = words.joined()
            sound = Array(Phonetic.key(joined))
            heardAs = entry.heardAs
                .map { Token.scan($0).map(\.fullKey) }
                .filter { !$0.isEmpty && $0.count <= Self.maxWindow }
            autoMatch = !words.isEmpty && words.count <= 4
                && term.allSatisfy { $0.isLetter || $0.isNumber || " -'’".contains($0) }
        }
    }
}

// MARK: - Tokens

private struct Token {
    /// The whole word in the text, possessive included.
    let range: Range<String.Index>
    /// Lowercased, accents removed, possessive dropped.
    let key: String
    /// `key` with the possessive kept, for matching phrases.
    let fullKey: String
    /// A trailing "'s", put back after a replacement.
    let suffix: String
    /// Part of a URL, path, email address or identifier.
    let protected: Bool

    private static let pattern = try! NSRegularExpression(
        pattern: "[\\p{L}\\p{N}]+(?:['’][\\p{L}\\p{N}]+)*"
    )

    static func scan(_ text: String) -> [Token] {
        let ns = NSRange(text.startIndex..., in: text)
        return pattern.matches(in: text, range: ns).compactMap { result in
            guard let range = Range(result.range, in: text) else { return nil }
            let word = String(text[range])
            var suffix = ""
            var base = word
            for possessive in ["'s", "’s", "'S", "’S"] where word.count > 2 && word.hasSuffix(possessive) {
                suffix = String(word.suffix(2))
                base = String(word.dropLast(2))
            }
            return Token(
                range: range,
                key: normalize(base),
                fullKey: normalize(word),
                suffix: suffix,
                protected: isProtected(range, in: text)
            )
        }
    }

    static func normalize(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .lowercased()
            .replacingOccurrences(of: "’", with: "'")
    }

    private static func isProtected(_ range: Range<String.Index>, in text: String) -> Bool {
        let joiners: Set<Character> = ["/", "@", "_", "\\", "#", ":", "="]
        if range.lowerBound > text.startIndex {
            let before = text[text.index(before: range.lowerBound)]
            if joiners.contains(before) { return true }
            if before == "." {
                let dot = text.index(before: range.lowerBound)
                if dot > text.startIndex, text[text.index(before: dot)].isLetter
                    || text[text.index(before: dot)].isNumber { return true }
            }
        }
        if range.upperBound < text.endIndex {
            let after = text[range.upperBound]
            if joiners.contains(after) && after != ":" { return true }
            if after == "." {
                let next = text.index(after: range.upperBound)
                if next < text.endIndex, text[next].isLetter || text[next].isNumber { return true }
            }
        }
        return false
    }
}

// MARK: - Sound

/// A rough English sound key: enough to see that "ruma", "rooma" and "rumah"
/// sound like "Ruhma", or "kodex" like "Codex".
enum Phonetic {
    static func key(_ word: String) -> [Character] {
        let letters = Array(Token.normalize(word).filter { $0.isLetter || $0.isNumber })
        var out: [Character] = []
        var index = 0
        func at(_ offset: Int) -> Character? {
            let i = index + offset
            return i >= 0 && i < letters.count ? letters[i] : nil
        }
        while index < letters.count {
            let c = letters[index]
            let next = at(1)
            var emit: [Character] = []
            var skip = 1
            switch c {
            case "p" where next == "h": emit = ["f"]; skip = 2
            case "c" where next == "k": emit = ["k"]; skip = 2
            case "c" where next == "h": emit = ["x"]; skip = 2
            case "s" where next == "h": emit = ["x"]; skip = 2
            case "c" where next == "e" || next == "i" || next == "y": emit = ["s"]
            case "c", "q": emit = ["k"]
            case "z": emit = ["s"]
            case "y": emit = ["i"]
            case "o" where next == "o": emit = ["u"]; skip = 2
            case "e" where next == "e": emit = ["i"]; skip = 2
            case "h":
                // Silent after a vowel ("Ruhma", "rumah").
                if let previous = at(-1), "aeiouy".contains(previous) { emit = [] } else { emit = ["h"] }
            default: emit = [c]
            }
            for e in emit where out.last != e { out.append(e) }
            index += skip
        }
        return out
    }

    static func distance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var previous = Array(0...b.count)
        var current = previous
        for i in 1...a.count {
            current[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return previous[b.count]
    }
}

// MARK: - Spell checking

/// Whether a word is ordinary English, by the system spell checker. Answers
/// are cached; the checker is only touched on the main thread.
enum SpellCheck {
    private static var cache: [String: Bool] = [:]

    static func isKnownWord(_ word: String) -> Bool {
        if Thread.isMainThread { return lookUp(word) }
        return DispatchQueue.main.sync { lookUp(word) }
    }

    private static func lookUp(_ word: String) -> Bool {
        if let known = cache[word] { return known }
        let miss = NSSpellChecker.shared.checkSpelling(
            of: word, startingAt: 0, language: "en", wrap: false,
            inSpellDocumentWithTag: 0, wordCount: nil
        )
        let known = miss.location == NSNotFound
        if cache.count > 5_000 { cache.removeAll() }
        cache[word] = known
        return known
    }
}
