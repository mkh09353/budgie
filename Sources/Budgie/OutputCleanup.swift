import AppKit
import ApplicationServices

/// Which cleanup steps a dictation goes through. One set applies everywhere;
/// an app can have its own (`AppCleanupRule`).
struct CleanupSteps: Codable, Equatable {
    /// "um", "uh", "erm" and stuttered small words ("the the").
    var removeFillers = true
    /// "comma", "question mark", "new line" and friends become the symbol.
    var spokenPunctuation = true
    /// A space before text typed right after a word, and a capital (or not)
    /// to match where the cursor is.
    var smartSpacing = true
    /// Apple Intelligence rewrites the finished text (Punctuated mode).
    var aiRewrite = false
    /// Extra instructions for the rewrite, e.g. "Casual, no full stops".
    var rewriteStyle = ""

    init() {}

    // Tolerates keys added in later versions.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = CleanupSteps()
        removeFillers = try c.decodeIfPresent(Bool.self, forKey: .removeFillers) ?? defaults.removeFillers
        spokenPunctuation = try c.decodeIfPresent(Bool.self, forKey: .spokenPunctuation)
            ?? defaults.spokenPunctuation
        smartSpacing = try c.decodeIfPresent(Bool.self, forKey: .smartSpacing) ?? defaults.smartSpacing
        aiRewrite = try c.decodeIfPresent(Bool.self, forKey: .aiRewrite) ?? defaults.aiRewrite
        rewriteStyle = try c.decodeIfPresent(String.self, forKey: .rewriteStyle) ?? defaults.rewriteStyle
    }
}

/// Cleanup steps for one app, used instead of the global ones while it's in
/// front.
struct AppCleanupRule: Codable, Identifiable, Equatable {
    var id = UUID()
    var bundleID: String
    var appName: String
    var steps: CleanupSteps
}

/// The text side of a dictation's cleanup: everything but the rewrite, which
/// is asynchronous and lives in `AIRewriter`.
struct CleanupPipeline {
    var steps: CleanupSteps
    var vocabulary: VocabularyCorrector
    /// The text just before the cursor, when typing and accessibility could
    /// read it; nil leaves spacing and the first capital as they are.
    var textBeforeCursor: String?

    /// Vocabulary, fillers and spoken punctuation, then (with
    /// `fitToCursor`) spacing and capitals for where the text goes.
    func clean(_ text: String, fitToCursor: Bool = true) -> String {
        var out = vocabulary.apply(to: text)
        if steps.removeFillers { out = TextCleanup.removingFillers(from: out) }
        if steps.spokenPunctuation { out = TextCleanup.applyingSpokenPunctuation(to: out) }
        if fitToCursor { out = fit(out) }
        return out
    }

    func fit(_ text: String) -> String {
        guard steps.smartSpacing, let before = textBeforeCursor else { return text }
        // A vocabulary term ("Claude") keeps its capital mid-sentence.
        return TextCleanup.fitting(text, after: before, keepsCapital: { word in
            vocabulary.apply(to: word.lowercased()) == word
        })
    }
}

// MARK: - Text steps

enum TextCleanup {
    // MARK: Fillers

    private static let fillerPattern = try! NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{N}'’\\-])(?:[Uu]m+|[Uu]h+|[Ee]rm+|[Ee]r|[Aa]h+|[Hh]mm+)(?![\\p{L}\\p{N}'’\\-])"
    )
    /// Small words a speaker stutters ("the the"). Not "that" or "had",
    /// which repeat in correct English.
    private static let repeatPattern = try! NSRegularExpression(
        pattern: "\\b(i|we|the|a|an|to|and|so|it|is|in|of|on|you|they|he|she|my|our|for|but|with|this)"
            + "(?:[ \\t]+\\1)+\\b",
        options: [.caseInsensitive]
    )

    /// Removes hesitations ("um", "uh", "erm", "er", "ah", "hmm") written as
    /// whole words in lowercase or with a capital first letter, so "umbrella",
    /// "ER" and "uh-huh" stay. The comma or ellipsis that comes with one goes
    /// too, and a capital that started a sentence moves to the next word.
    static func removingFillers(from text: String) -> String {
        let s = NSMutableString(string: text)
        let matches = fillerPattern.matches(in: text, range: NSRange(location: 0, length: s.length))
        for match in matches.reversed() {
            var start = match.range.location
            var end = NSMaxRange(match.range)
            let filler = s.substring(with: match.range)
            func char(_ i: Int) -> Character? {
                i >= 0 && i < s.length ? Character(UnicodeScalar(s.character(at: i)) ?? " ") : nil
            }
            // Its comma or ellipsis, then the space after it.
            let afterFiller = end
            while let c = char(end), c == "," || c == "…" { end += 1 }
            while char(end) == ".", char(end + 1) == ".", char(end + 2) == "." { end += 3 }
            let hadComma = end > afterFiller
            while let c = char(end), c == " " || c == "\t" { end += 1 }
            let next = char(end)
            var leadIn = start
            while let c = char(leadIn - 1), c == " " || c == "\t" { leadIn -= 1 }
            let commaBefore = char(leadIn - 1) == ","
            var replacement = ""
            if next == nil || ".?!,;:".contains(next!) {
                // Before closing punctuation or the end, the comma that led
                // in goes too: "I think, um." -> "I think."
                start = commaBefore ? leadIn - 1 : leadIn
                while let c = char(start - 1), c == " " || c == "\t" { start -= 1 }
            } else if hadComma, commaBefore {
                // Set off by commas: "we should, uh, ship" -> "we should ship".
                start = leadIn - 1
                replacement = " "
            }
            let atSentenceStart = isSentenceStart(s.substring(to: start))
            s.replaceCharacters(in: NSRange(location: start, length: end - start), with: replacement)
            if !replacement.isEmpty { start += 1 }
            if atSentenceStart, filler.first?.isUppercase == true {
                capitalizeFirstLetter(in: s, from: start)
            }
            // "Um. Next" leaves a stray full stop at a sentence start.
            if atSentenceStart, let c = char(start), ".,".contains(c) {
                var stop = start + 1
                while let c = char(stop), c == " " { stop += 1 }
                s.replaceCharacters(in: NSRange(location: start, length: stop - start), with: "")
                capitalizeFirstLetter(in: s, from: start)
            }
        }
        var out = repeatPattern.stringByReplacingMatches(
            in: s as String, range: NSRange(location: 0, length: s.length), withTemplate: "$1"
        )
        out = out.trimmingCharacters(in: .whitespaces)
        if out.allSatisfy({ $0.isPunctuation || $0.isWhitespace }) { return "" }
        return out
    }

    // MARK: Spoken punctuation

    private enum Kind { case sentenceEnd, joined, lineBreak, open, close }

    private static let spoken: [(phrases: [String], symbol: String, kind: Kind)] = [
        (["new paragraph"], "\n\n", .lineBreak),
        (["new line"], "\n", .lineBreak),
        (["question mark"], "?", .sentenceEnd),
        (["exclamation point", "exclamation mark"], "!", .sentenceEnd),
        (["full stop", "period"], ".", .sentenceEnd),
        (["semicolon", "semi colon"], ";", .joined),
        (["colon"], ":", .joined),
        (["comma"], ",", .joined),
        (["open paren", "open parenthesis", "open bracket"], "(", .open),
        (["close paren", "close parenthesis", "close bracket"], ")", .close),
    ]

    /// Words that, said just before, mean the speaker is talking about the
    /// mark rather than dictating it: "add a comma", "the trial period".
    private static let mentionWords: Set<String> = [
        "a", "an", "the", "this", "that", "these", "those", "each", "every", "any", "some", "one",
        "no", "my", "your", "our", "their", "his", "her", "its", "another", "extra", "missing",
        "which", "what", "trial", "grace", "waiting", "time", "same", "first", "last", "next",
    ]

    private static let spokenPattern: NSRegularExpression = {
        let phrases = spoken.flatMap(\.phrases)
            .sorted { $0.count > $1.count }
            .map { $0.replacingOccurrences(of: " ", with: "[ \\t]+") }
        return try! NSRegularExpression(
            // The punctuation a model wraps around a command goes with it.
            pattern: "(?:[ \\t]*[,.;:](?=[ \\t]*\\b(?:\(phrases.joined(separator: "|")))))?[ \\t]*"
                + "\\b(\(phrases.joined(separator: "|")))\\b(?:[,.;:!?](?=\\s|$))?",
            options: [.caseInsensitive]
        )
    }()

    /// Turns spoken punctuation into the marks: "done comma thanks" ->
    /// "done, thanks", "ok question mark" -> "ok?", "new line" -> a line
    /// break. A mark that's being talked about ("add a comma here", "a
    /// period of time") stays a word.
    static func applyingSpokenPunctuation(to text: String) -> String {
        let s = NSMutableString(string: text)
        let matches = spokenPattern.matches(in: text, range: NSRange(location: 0, length: s.length))
        for match in matches.reversed() {
            let phrase = s.substring(with: match.range(at: 1)).lowercased()
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard let command = spoken.first(where: { $0.phrases.contains(phrase) }) else { continue }
            let before = s.substring(to: match.range.location)
            let after = s.substring(from: NSMaxRange(match.range))
            if let previous = lastWord(in: before), mentionWords.contains(previous) { continue }
            if phrase == "period", firstWord(in: after) == "of" { continue }
            if command.kind == .open, before.isEmpty && after.trimmingCharacters(in: .whitespaces).isEmpty {
                continue
            }

            var range = match.range
            var replacement = command.symbol
            if command.kind == .lineBreak {
                // A sentence end before a line break stays: "Hi. New paragraph."
                let lead = s.substring(with: NSRange(location: range.location,
                                                     length: match.range(at: 1).location - range.location))
                if lead.contains(where: { ".?!".contains($0) }) {
                    var location = match.range(at: 1).location
                    while location > range.location,
                          [0x20, 0x09].contains(s.character(at: location - 1)) { location -= 1 }
                    range = NSRange(location: location, length: NSMaxRange(range) - location)
                }
            }
            switch command.kind {
            case .lineBreak, .open:
                // No space after a line break or an opening bracket.
                var end = NSMaxRange(range)
                while end < s.length, s.character(at: end) == 0x20 { end += 1 }
                range.length = end - range.location
                if command.kind == .open, !before.isEmpty, !before.hasSuffix("\n") { replacement = " (" }
            case .sentenceEnd, .joined, .close:
                if let next = after.first, !next.isWhitespace, !".,;:!?)".contains(next) {
                    replacement += " "
                }
            }
            s.replaceCharacters(in: range, with: replacement)
            if command.kind == .sentenceEnd || command.kind == .lineBreak {
                capitalizeFirstLetter(in: s, from: range.location + (replacement as NSString).length)
            }
        }
        return s as String
    }

    // MARK: Fitting to the cursor

    /// Joins `text` onto what's before the cursor: a space after a word, a
    /// capital at a sentence start, lowercase mid-sentence ("so I think"
    /// after "Yes and"). `keepsCapital` protects names from the vocabulary;
    /// "I" and acronyms always keep theirs.
    static func fitting(_ text: String, after before: String,
                        keepsCapital: (String) -> Bool = { _ in false },
                        isKnownWord: (String) -> Bool = SpellCheck.isKnownWord) -> String {
        guard let first = text.first else { return text }
        var out = text
        let lastChar = before.last
        let trimmed = before.trimmingCharacters(in: .whitespaces)

        // Spacing.
        if let lastChar, !lastChar.isWhitespace, !"([{\"'“‘/-@#_".contains(lastChar),
           first.isLetter || first.isNumber || "(\"“".contains(first) {
            out = " " + out
        }

        // Capitals.
        guard let letterIndex = out.firstIndex(where: { $0.isLetter }),
              out[out.startIndex..<letterIndex].allSatisfy({ $0.isWhitespace || "(\"“'‘".contains($0) })
        else { return out }
        let word = String(out[letterIndex...].prefix(while: { $0.isLetter || $0 == "'" || $0 == "’" }))
        if isSentenceStart(trimmed) || trimmed.last == "\n" {
            out.replaceSubrange(letterIndex...letterIndex, with: String(out[letterIndex]).uppercased())
        } else if let last = trimmed.last, last.isLetter || last.isNumber || last == "," {
            let isPronounI = word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’")
            let isAcronym = word.count > 1 && word.allSatisfy { $0.isUppercase || !$0.isLetter }
            if !isPronounI, !isAcronym, !keepsCapital(word), isKnownWord(word.lowercased()) {
                out.replaceSubrange(letterIndex...letterIndex, with: String(out[letterIndex]).lowercased())
            }
        }
        return out
    }

    // MARK: Helpers

    /// True at the very start of a text or after a sentence end or line break.
    static func isSentenceStart(_ before: String) -> Bool {
        let trimmed = before.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        guard let last = trimmed.last else { return true }
        return ".?!\n".contains(last)
    }

    private static func capitalizeFirstLetter(in s: NSMutableString, from location: Int) {
        var i = location
        while i < s.length {
            let unit = s.substring(with: NSRange(location: i, length: 1))
            if unit == "\n" || unit == " " || unit == "\t" || unit == "\"" || unit == "“" || unit == "(" {
                i += 1
                continue
            }
            if unit.first?.isLetter == true {
                s.replaceCharacters(in: NSRange(location: i, length: 1), with: unit.uppercased())
            }
            return
        }
    }

    private static func lastWord(in text: String) -> String? {
        let word = text.reversed().drop(while: { !$0.isLetter }).prefix(while: { $0.isLetter || $0 == "'" })
        return word.isEmpty ? nil : String(word.reversed()).lowercased()
    }

    private static func firstWord(in text: String) -> String? {
        let word = text.drop(while: { !$0.isLetter }).prefix(while: { $0.isLetter })
        return word.isEmpty ? nil : word.lowercased()
    }
}

// MARK: - Cursor context

enum CursorContext {
    private static let queue = DispatchQueue(label: "com.maxheadley.budgie.cursor-context")

    /// Reads up to `limit` characters before the cursor in the focused text
    /// field, off the main thread; `completion` runs on the main thread with
    /// nil when the app doesn't say (terminals, canvas apps, no field).
    static func read(limit: Int = 80, completion: @escaping (String?) -> Void) {
        queue.async {
            let text = textBeforeCursor(limit: limit)
            DispatchQueue.main.async { completion(text) }
        }
    }

    static func textBeforeCursor(limit: Int = 80) -> String? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.25)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focusedRef)
                == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return nil
        }
        let focused = focusedRef as! AXUIElement

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, &rangeRef)
                == .success, let rangeRef, CFGetTypeID(rangeRef) == AXValueGetTypeID() else {
            return nil
        }
        var selection = CFRange()
        guard AXValueGetValue(rangeRef as! AXValue, .cfRange, &selection), selection.location >= 0 else {
            return nil
        }
        if selection.location == 0 { return "" }

        let start = max(0, selection.location - limit)
        var wanted = CFRange(location: start, length: selection.location - start)
        if let value = AXValueCreate(.cfRange, &wanted) {
            var textRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                focused, kAXStringForRangeParameterizedAttribute as CFString, value, &textRef
            ) == .success, let text = textRef as? String {
                return text
            }
        }
        // Fall back to the whole value, for fields without ranged reads.
        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef) == .success,
              let value = valueRef as? String else { return nil }
        let ns = value as NSString
        guard selection.location <= ns.length else { return nil }
        return ns.substring(with: NSRange(location: start, length: selection.location - start))
    }
}
