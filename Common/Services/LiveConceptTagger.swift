//
//  LiveConceptTagger.swift
//  Common
//
//  The tagger, driven while someone types.
//

import Foundation

/// Narrows a match's readings using the sentence it sits in.
///
/// **The sentence, and nothing wider.** This signature is the constraint, not a suggestion about
/// one: a disambiguator cannot see the document, so it cannot prefer the reading that fits what
/// the document is already about — which is the divergence test with its sign flipped, and would
/// erase the signal by construction. Sentence-local language ("the planet's orbit") is different
/// in kind: it is linguistic evidence, independent of ancestry, and using it costs nothing.
///
/// `async` because the intended implementation is a Foundation Models call, and because
/// disambiguation must not sit in the keystroke path. A lookup is 7 µs; a model is not.
///
/// Implementations must respect `AmbiguityAnalysis.isCrossBranch`: narrowing *within* a sense is
/// free, and choosing *between* senses needs real evidence or should be left open for the author.
public protocol ConceptDisambiguator: Sendable {
    func resolve(
        _ match: ConceptMatch,
        sentence: String,
        ambiguity: AmbiguityAnalysis
    ) async -> [ScoredConcept]
}

/// Maintains the concept tags for one block of prose as it is edited.
///
/// ## Why a block, not a document
///
/// The caller hands over one block's text — a paragraph, a `DocumentBlock`. That is the editorial
/// unit and it is also what keeps the cost honest: re-tagging a *document* on every keystroke is
/// O(document) and would stutter, which is the actual reason a slower cadence looks tempting. Per
/// block, and re-evaluating only the words the edit could have changed, the work is small enough
/// that firing on every word boundary is free — measured at 7.1 µs per lookup against the real
/// pack, so roughly 43 µs for a completed word at three-word lookahead.
///
/// ## Why word boundaries and not sentences
///
/// A word is complete when a boundary character arrives; that is the earliest moment its identity
/// is knowable. Waiting for the end of a sentence would be waiting past the moment the author was
/// looking at the word — and the flash of a pin is only useful while their attention is still
/// there. It is also the cheapest author-confirmation available, which matters because the author
/// is one of the three legitimate disambiguation sources.
///
/// ## What it does not do
///
/// Ancestry walks. Depth, the sawtooth and divergence all need them and none of them needs to be
/// current to the keystroke, so they are left to a caller that can run when the typing stops.
/// This class answers "what concept is that word", quickly, and nothing else.
public final class LiveConceptTagger {

    public struct Options: Sendable {
        /// How far back an edit can reach. Must be at least the tagger's `maxNGramWords`, because
        /// a newly typed word can extend an earlier match — "New" is a concept and so is
        /// "New York City", and the shorter reading has to be withdrawn when the longer arrives.
        public var lookbackWords: Int

        /// The largest insertion still treated as typing. Beyond this it is a paste and earns a
        /// rescan even if it ends mid-word.
        ///
        /// Without the limit, pasting a paragraph that ends mid-word is indistinguishable from
        /// typing one character into a word, so nothing would be reported until the author's next
        /// keystroke — which might be much later, or never. Four units rather than one because a
        /// keystroke is not always one unit: an IME commit, predictive text and an astral-plane
        /// character all arrive as several.
        public var typedInsertionLimit: Int

        public init(lookbackWords: Int = 3, typedInsertionLimit: Int = 4) {
            self.lookbackWords = lookbackWords
            self.typedInsertionLimit = typedInsertionLimit
        }
    }

    /// What changed, in the terms a caller needs to draw it.
    ///
    /// ## Why `appeared` lags a word behind
    ///
    /// Typing "contract law" produces a match on "contract" the moment the space after it
    /// arrives, and that match reads `written contract`. One word later it is withdrawn and
    /// replaced by `contract law`. Typing "heavy metal" goes through `heavy aircraft` first.
    ///
    /// Reporting those as they happen means the editor draws a confident, wrong reading and then
    /// takes it back — which is worse than drawing nothing, because the author may look during
    /// the wrong half. So a match is reported in `appeared` only once a completed word sits after
    /// it and nothing can extend it further. The pin arrives one word late, which nobody notices,
    /// instead of arriving immediately and lying.
    ///
    /// The trailing match is still available in `tentative` for a caller that wants it — an
    /// inspector, or a UI that shows the current word differently on purpose.
    public struct Update: Sendable, Equatable {
        /// Newly tagged **and settled** — no following word can extend it. This is what draws a
        /// pin.
        public let appeared: [ConceptMatch]
        /// Matches ending at the last completed word, which the next word may still swallow.
        /// Deliberately kept out of `appeared`: drawing these is what makes the editor flash a
        /// wrong reading and take it back. See `Update`'s note.
        public let tentative: [ConceptMatch]
        /// Withdrawn — usually because a longer form swallowed a shorter one, or the text holding
        /// it was edited away.
        public let withdrawn: [ConceptMatch]
        /// The block's full current set, in document order.
        public let all: [ConceptMatch]
        /// True when the whole block was re-tagged rather than a window. A caller that animates
        /// `appeared` should not animate a rescan — a paste would flash every pin at once.
        public let wasFullRescan: Bool
    }

    private let tagger: ConceptTagger
    private let options: Options

    private var text: String = ""
    private var matches: [ConceptMatch] = []
    /// The settled matches as of the last update, so `appeared` and `withdrawn` are a diff over
    /// settled state rather than over everything the window happened to recompute.
    private var settled: [ConceptMatch] = []

    public init(tagger: ConceptTagger, options: Options = Options()) {
        self.tagger = tagger
        self.options = options
    }

    public var currentMatches: [ConceptMatch] { matches }

    // MARK: - Driving

    /// Feed the block's text and the cursor's UTF-16 offset after an edit.
    ///
    /// Returns nil when there is nothing to report — the text is unchanged, or the author is
    /// still inside a word. Mid-word is the common case and returning nil for it is most of why
    /// this is cheap.
    @discardableResult
    public func textDidChange(_ newText: String, cursor: Int) -> Update? {
        guard newText != text else { return nil }

        guard let insertion = pureInsertion(from: text, to: newText),
              insertion.offset + insertion.length == cursor,
              endsAtWordBoundary(newText, cursor: cursor)
        else {
            // A paste, a deletion, a cursor jump, or a word still being typed. The first three
            // need a rescan; the last needs nothing, and they are told apart by whether the text
            // actually differs in a way a window could describe.
            if isStillTypingAWord(from: text, to: newText, cursor: cursor) {
                text = newText
                return nil
            }
            return rescan(newText)
        }

        text = newText

        // Existing matches after the insertion point shift by its length — `settled` holds the
        // same objects and must move with them, or the next diff compares stale positions.
        settled = shift(settled, at: insertion.offset, by: insertion.length)
        let shifted = matches.map { match -> ConceptMatch in
            guard match.range.lowerBound >= insertion.offset else { return match }
            return ConceptMatch(
                range: (match.range.lowerBound + insertion.length) ..< (match.range.upperBound + insertion.length),
                surfaceForm: match.surfaceForm,
                wordCount: match.wordCount,
                candidates: match.candidates
            )
        }

        let window = windowStart(in: newText, before: cursor, existing: shifted)
        let kept = shifted.filter { $0.range.upperBound <= window || $0.range.lowerBound >= cursor }
        let dropped = shifted.filter { !($0.range.upperBound <= window || $0.range.lowerBound >= cursor) }

        let slice = ConceptTagger.substring(of: newText, utf16Range: window ..< cursor)
        let found = tagger.tag(slice).map { match in
            ConceptMatch(
                range: (match.range.lowerBound + window) ..< (match.range.upperBound + window),
                surfaceForm: match.surfaceForm,
                wordCount: match.wordCount,
                candidates: match.candidates
            )
        }

        matches = (kept + found).sorted { $0.range.lowerBound < $1.range.lowerBound }
        return diffSettled(in: newText, cursor: cursor, wasFullRescan: false)
    }

    /// Split the current matches into settled and tentative, and report the change in settled
    /// state since last time.
    ///
    /// The diff is by position and form rather than identity, because the window recomputes
    /// matches it already had; reporting those as new would pin every word again.
    private func diffSettled(in newText: String, cursor: Int, wasFullRescan: Bool) -> Update {
        let boundary = lastCompletedWordStart(in: newText, before: cursor)
        let settledNow = matches.filter { $0.range.upperBound <= boundary }
        let tentative = matches.filter { $0.range.upperBound > boundary }

        let previous = Set(settled.map(key))
        let current = Set(settledNow.map(key))
        let update = Update(
            appeared: settledNow.filter { !previous.contains(key($0)) },
            tentative: tentative,
            withdrawn: settled.filter { !current.contains(key($0)) },
            all: matches,
            wasFullRescan: wasFullRescan
        )
        settled = settledNow
        return update
    }

    /// Where the word immediately before `cursor` begins.
    ///
    /// A match ending at or after this point sits on the word the author just finished, and the
    /// next word may still extend it — "contract" becoming "contract law". Everything ending
    /// before it is safe to draw.
    private func lastCompletedWordStart(in s: String, before cursor: Int) -> Int {
        let units = Array(s.utf16)
        func isWordUnit(_ i: Int) -> Bool {
            guard i >= 0, i < units.count, let scalar = Unicode.Scalar(units[i]) else { return false }
            let c = Character(scalar)
            return c.isLetter || c.isNumber || c == "'" || c == "\u{2019}" || c == "-"
        }
        var index = min(cursor, units.count)
        while index > 0, !isWordUnit(index - 1) { index -= 1 }
        while index > 0, isWordUnit(index - 1) { index -= 1 }
        return index
    }

    /// Re-tag everything. Used for a paste or a deletion, and available to a caller that knows
    /// the text changed underneath it.
    ///
    /// Everything is settled here: there is no "word the author just finished" after a paste, so
    /// nothing is waiting to be extended.
    @discardableResult
    public func rescan(_ newText: String) -> Update {
        text = newText
        matches = tagger.tag(newText)
        return diffSettled(in: newText, cursor: newText.utf16.count + 1, wasFullRescan: true)
    }

    public func reset() {
        text = ""
        matches = []
        settled = []
    }

    private func shift(_ items: [ConceptMatch], at offset: Int, by length: Int) -> [ConceptMatch] {
        items.map { match in
            guard match.range.lowerBound >= offset else { return match }
            return ConceptMatch(
                range: (match.range.lowerBound + length) ..< (match.range.upperBound + length),
                surfaceForm: match.surfaceForm,
                wordCount: match.wordCount,
                candidates: match.candidates
            )
        }
    }

    // MARK: - Edit shape

    private struct Insertion { let offset: Int; let length: Int }

    /// The edit as a single insertion, if that is what it was.
    ///
    /// Compares a common prefix and a common suffix. Anything that is not "the old text with a run
    /// inserted" — a deletion, a replacement, a paste over a selection — returns nil and earns a
    /// rescan rather than a guess.
    private func pureInsertion(from old: String, to new: String) -> Insertion? {
        let a = Array(old.utf16), b = Array(new.utf16)
        guard b.count > a.count else { return nil }
        var prefix = 0
        while prefix < a.count, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < (a.count - prefix), a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        guard prefix + suffix == a.count else { return nil }
        return Insertion(offset: prefix, length: b.count - a.count)
    }

    /// Whether the character before the cursor closes a word.
    private func endsAtWordBoundary(_ s: String, cursor: Int) -> Bool {
        guard cursor > 0 else { return false }
        let units = Array(s.utf16)
        guard cursor <= units.count, let scalar = Unicode.Scalar(units[cursor - 1]) else { return false }
        let character = Character(scalar)
        return !(character.isLetter || character.isNumber || character == "'" || character == "\u{2019}" || character == "-")
    }

    /// An edit that only extended the word under the cursor. Nothing to report, and importantly
    /// nothing to recompute — this is the keystroke-by-keystroke case.
    private func isStillTypingAWord(from old: String, to new: String, cursor: Int) -> Bool {
        guard let insertion = pureInsertion(from: old, to: new),
              insertion.offset + insertion.length == cursor
        else { return false }
        guard insertion.length <= options.typedInsertionLimit else { return false }
        return !endsAtWordBoundary(new, cursor: cursor)
    }

    /// Where to start re-tagging: back far enough that a longer form could still be found.
    ///
    /// `lookbackWords` word-starts back from the cursor, then pulled further back if an existing
    /// match straddles that point — a match must be recomputed whole or its range would describe
    /// text it no longer covers.
    private func windowStart(in s: String, before cursor: Int, existing: [ConceptMatch]) -> Int {
        let units = Array(s.utf16)
        func isWordUnit(_ i: Int) -> Bool {
            guard let scalar = Unicode.Scalar(units[i]) else { return false }
            let c = Character(scalar)
            return c.isLetter || c.isNumber || c == "'" || c == "\u{2019}" || c == "-"
        }

        var index = min(cursor, units.count)
        var wordsBack = 0
        // +1 word of slack: the boundary just typed sits between the cursor and the word it
        // closed, so counting exactly `lookbackWords` would stop one word short.
        while index > 0, wordsBack <= options.lookbackWords {
            while index > 0, !isWordUnit(index - 1) { index -= 1 }
            guard index > 0 else { break }
            while index > 0, isWordUnit(index - 1) { index -= 1 }
            wordsBack += 1
        }

        var start = index
        for match in existing where match.range.lowerBound < start && match.range.upperBound > start {
            start = min(start, match.range.lowerBound)
        }
        return start
    }

    /// Position and surface form. Two matches with the same key are the same tag, however many
    /// times the window has been recomputed over them.
    private func key(_ match: ConceptMatch) -> String {
        "\(match.range.lowerBound)-\(match.range.upperBound):\(match.surfaceForm)"
    }

    // MARK: - Sentences

    /// The sentence containing `offset`, for handing to a `ConceptDisambiguator`.
    ///
    /// Deliberately crude — split on `.`, `!`, `?` and newlines. It does not need to be right
    /// about "Dr." or "e.g."; it needs to hand a model enough local language to tell a planet from
    /// a metal, and a slightly over-long sentence does that just as well as an exact one. What it
    /// must never do is return the whole document, which is why it is here rather than left to a
    /// caller who might.
    public static func sentence(containing offset: Int, in text: String) -> String {
        let units = Array(text.utf16)
        guard !units.isEmpty else { return "" }
        let terminators: Set<UInt16> = [0x2E, 0x21, 0x3F, 0x0A]   // . ! ? newline

        var start = min(offset, units.count - 1)
        while start > 0, !terminators.contains(units[start - 1]) { start -= 1 }
        var end = min(offset, units.count)
        while end < units.count, !terminators.contains(units[end]) { end += 1 }
        if end < units.count { end += 1 }

        return ConceptTagger
            .substring(of: text, utf16Range: start ..< end)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
