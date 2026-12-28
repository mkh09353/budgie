import XCTest
@testable import Budgie

final class VocabularyTests: XCTestCase {
    /// Stands in for the system spell checker: the ordinary words these
    /// transcripts use.
    private static let english: Set<String> = [
        "i'm", "sending", "the", "invoice", "to", "tomorrow", "ask", "fix", "build", "then",
        "have", "review", "it", "said", "onboarding", "flow", "is", "broken", "can", "you",
        "open", "and", "paste", "output", "both", "shipped", "updates", "today", "code",
        "codes", "coder", "codec", "clause", "claude", "cog", "x", "med", "sunder", "a", "lot",
        "in", "rome", "roma", "we", "use", "for", "notes", "my", "email", "write",
    ]

    private func corrector(_ entries: [VocabularyEntry]) -> VocabularyCorrector {
        VocabularyCorrector(entries: entries, isKnownWord: { Self.english.contains($0) })
    }

    private let mine: [VocabularyEntry] = [
        VocabularyEntry(term: "Medsender"),
        VocabularyEntry(term: "Claude"),
        VocabularyEntry(term: "Claude Code", heardAs: ["claude cog", "cloud code"]),
        VocabularyEntry(term: "Ruhma"),
        VocabularyEntry(term: "Codex"),
    ]

    // What the Live model actually wrote for macOS `say` reading these lines.

    func testLiveModelMishearings() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "i'm sending the medsender invoice to ruma tomorrow"),
                       "i'm sending the Medsender invoice to Ruhma tomorrow")
        XCTAssertEqual(fix.apply(to: "ask claude cog to fix the build then have code x review it"),
                       "ask Claude Code to fix the build then have Codex review it")
        XCTAssertEqual(fix.apply(to: "ruma said medsunder's onboarding flow is broken"),
                       "Ruhma said Medsender's onboarding flow is broken")
        XCTAssertEqual(fix.apply(to: "can you open claude and paste the codex output"),
                       "can you open Claude and paste the Codex output")
    }

    func testPunctuatedText() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "Ruma, can you ask Cloud Code? Then Med-Sender."),
                       "Ruhma, can you ask Claude Code? Then Medsender.")
        XCTAssertEqual(fix.apply(to: "MedSender and Claude code both shipped."),
                       "Medsender and Claude Code both shipped.")
    }

    func testRealWordsAreNotSoundAlikes() {
        let fix = corrector(mine)
        let text = "the codes and the coder fix a clause in the codec"
        XCTAssertEqual(fix.apply(to: text), text)
    }

    func testShortNamesMustSoundTheSame() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "rooma and rumah"), "Ruhma and Ruhma")
        // "Roma" isn't in the spell checker but is one sound off.
        let fixUnknownRoma = VocabularyCorrector(entries: mine, isKnownWord: { _ in false })
        XCTAssertEqual(fixUnknownRoma.apply(to: "in Roma"), "in Roma")
    }

    func testSplitWordsRunTogether() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "med sunder is broken"), "Medsender is broken")
        XCTAssertEqual(fix.apply(to: "med sender"), "Medsender")
    }

    func testSoundAlikeDoesNotSwallowTheNextWord() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "medsender a lot"), "Medsender a lot")
        XCTAssertEqual(fix.apply(to: "codex a lot"), "Codex a lot")
    }

    func testLongestTermWins() {
        let fix = corrector(mine)
        XCTAssertEqual(fix.apply(to: "claude code and claude"), "Claude Code and Claude")
    }

    func testURLsPathsAndEmailsAreLeftAlone() {
        let fix = corrector(mine)
        let text = "see medsender.com and ~/code/ruma and ruma@medsender.io"
        XCTAssertEqual(fix.apply(to: text), text)
        XCTAssertEqual(fix.apply(to: "Use medsender. Then ruma."), "Use Medsender. Then Ruhma.")
    }

    func testHeardAsReplacesAnyText() {
        let fix = corrector([VocabularyEntry(term: "max@example.com", heardAs: ["my email"])])
        XCTAssertEqual(fix.apply(to: "write to my email"), "write to max@example.com")
        XCTAssertEqual(fix.apply(to: "my emails"), "my emails")
    }

    func testWordBoundaries() {
        let fix = corrector([VocabularyEntry(term: "Codex")])
        XCTAssertEqual(fix.apply(to: "codexes"), "codexes")
        XCTAssertEqual(fix.apply(to: "codex, codex."), "Codex, Codex.")
        XCTAssertEqual(fix.apply(to: "code, x"), "code, x")
    }

    func testIdempotent() {
        let fix = corrector(mine)
        let once = fix.apply(to: "ask claude cog and ruma about medsunder in code x")
        XCTAssertEqual(fix.apply(to: once), once)
    }

    func testEmptyVocabularyChangesNothing() {
        let fix = corrector([VocabularyEntry(term: "  ")])
        XCTAssertTrue(fix.isEmpty)
        XCTAssertEqual(fix.apply(to: "ruma"), "ruma")
    }

    func testPhoneticKey() {
        XCTAssertEqual(String(Phonetic.key("Ruhma")), String(Phonetic.key("rooma")))
        XCTAssertEqual(String(Phonetic.key("Codex")), String(Phonetic.key("kodex")))
    }
}
