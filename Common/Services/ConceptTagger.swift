//
//  ConceptTagger.swift
//  Common
//
//  The piece of code that calls the concept store. Given a span of prose — a sentence, a
//  paragraph, whatever the caller decides to hand it — it finds the n-grams that name concepts
//  and returns them with their character ranges.
//
//  This is the bottom of the stack described in `CONCEPT_TOPOLOGY.md`. Depth, the sawtooth and
//  divergence are all computed from a sequence of `ConceptMatch` in document order; none of them
//  reads the text directly. Getting this layer's output honest is therefore the whole game — a
//  tagger that quietly resolves ambiguity by context makes the divergence reading impossible, and
//  does so invisibly, because the evidence it removes is exactly the evidence that reading needs.
//
//  What this is *not*: an NLP pipeline. There is no part-of-speech tagging, no entity recogniser,
//  no model. It is longest-match lookup against a dictionary of surface forms, which is what
//  `VariableIngest` does for variables — "reading tagged slots, never NLP" — pushed one step
//  earlier, to before the author has tagged anything.
//

import Foundation

public struct ConceptTagger: Sendable {

    // MARK: - Options

    public struct Options: Sendable {
        /// Longest n-gram to try, in words. Three covers most multi-word Wikidata labels;
        /// raising it costs a lookup per word per extra length for a thin tail of matches.
        public var maxNGramWords: Int

        /// Candidates below this confidence are dropped, and a span with no surviving candidate
        /// is not returned at all.
        ///
        /// **The default keeps everything.** Where the bar sits depends on what the caller does
        /// with a match, and those uses are far apart: drawing a provisional underline under a
        /// word while someone types can afford to be wrong, and writing a row into
        /// `document_concepts` cannot. Picking a number here would impose the stricter caller's
        /// bar on the looser one while looking like a calibrated default, which it would not be.
        ///
        /// **A single word cannot score above 0.60** — 0.35 base, +0.10 unique, +0.15 for a
        /// mid-sentence capital. So any threshold above 0.60 excludes single words *by
        /// construction*, not by judgement, and that is worth knowing before picking one.
        ///
        /// Measured over 27,836 words of real prose against the real pack:
        ///
        /// | bar | matches | what survives |
        /// |---|---|---|
        /// | 0 | 9,299 | everything, including `moved`, `toxic`, `small` — Wikidata has classes for all of them |
        /// | 0.45 | 1,260 | + unambiguous single words |
        /// | 0.60 | 485 | multi-word forms, and capitalised unambiguous single words |
        /// | 0.70 | 236 | **multi-word forms only** |
        ///
        /// On a Bible-study script, 0.60 was the readable line: *Judaism*, *Torah*, *Aramaic*,
        /// *Persians*, *Mediterranean*. At 0.70 every one of those disappeared, because each is a
        /// single word, and what remained was only compounds like *Tribes of Israel*.
        ///
        /// The bar is judged on a span's **best** reading and drops the whole span or none of
        /// it; it never prunes the readings inside one. It used to, and the consequence was
        /// worse than untidy: clustering runs over whatever candidates survive, so the *meaning*
        /// of a span depended on a display setting — `Jewish community` read as *Jewish
        /// community* at 0.70 and *qahal* at 0.60 — and weak competing readings were filtered
        /// away before anything could notice they competed. The same 236 matches reported 2
        /// contested spans before the fix and 11 after.
        public var minimumConfidence: Double

        /// Single words that are never worth a lookup. English only, which is a real limitation
        /// and not a temporary one: a tagger for another language needs its own list, and the
        /// n-gram approach itself assumes space-separated words.
        public var stopwords: Set<String>

        public init(
            maxNGramWords: Int = 3,
            minimumConfidence: Double = 0,
            stopwords: Set<String> = ConceptTagger.defaultStopwords
        ) {
            self.maxNGramWords = maxNGramWords
            self.minimumConfidence = minimumConfidence
            self.stopwords = stopwords
        }
    }

    private let store: ConceptStore
    public let options: Options

    public init(store: ConceptStore, options: Options = Options()) {
        self.store = store
        self.options = options
    }

    // MARK: - Tagging

    /// Concepts named in `text`, in document order, non-overlapping.
    ///
    /// Ranges are UTF-16 offsets into `text`, so a caller holding an `NSAttributedString` can use
    /// `ConceptMatch.nsRange` directly.
    public func tag(_ text: String) -> [ConceptMatch] {
        let words = ConceptTagger.words(in: text)
        guard !words.isEmpty else { return [] }

        var matches: [ConceptMatch] = []
        var index = 0

        // Longest-first from each position, then skip past what was taken. Greedy left-to-right
        // rather than a global optimum: "New York City" should be one concept, not "New York"
        // followed by a stray "City", and no scoring scheme that looks only at surface forms can
        // tell which of two overlapping readings the author meant anyway.
        while index < words.count {
            var taken = false
            let maxLength = min(options.maxNGramWords, words.count - index)

            for length in stride(from: maxLength, through: 1, by: -1) {
                let span = words[index ..< (index + length)]
                guard let match = evaluate(span: Array(span), in: text) else { continue }
                matches.append(match)
                index += length
                taken = true
                break
            }

            if !taken { index += 1 }
        }

        return matches
    }

    /// One n-gram, looked up and scored. `nil` when nothing claims it or nothing clears the bar.
    private func evaluate(span: [Word], in text: String) -> ConceptMatch? {
        guard let first = span.first, let last = span.last else { return nil }

        // A span may not begin or end with a stopword.
        //
        // Measured against real prose rather than reasoned about. Only rejecting a *whole* span
        // of stopwords let "is a" through, which matched `instance of` — a Wikidata property,
        // tagged out of two grammatical words, and the worst output the tagger produced. Leading
        // stopwords are the same failure one step smaller: "the sun" matched `Sun` and reported a
        // span a character wider than the concept, because the article is grammar the author
        // typed, not part of what they named.
        //
        // Interior stopwords stay welcome — "field of study" and "House of Lords" are
        // disqualified by neither rule. Edges are where grammar attaches; middles are where
        // compound names live.
        //
        // The cost is real and accepted: "The Hague" and "The Beatles" carry their article. Both
        // are proper nouns, which makes them leaves, which the v1 pack does not hold anyway.
        if let first = span.first, options.stopwords.contains(first.normalised) { return nil }
        if let last = span.last, options.stopwords.contains(last.normalised) { return nil }

        let range = first.range.lowerBound ..< last.range.upperBound
        let surfaceForm = ConceptTagger.substring(of: text, utf16Range: range)

        var candidates = store.candidates(for: surfaceForm)

        // Plural fallback: pack labels are singular ("metallic glass") and prose is routinely
        // plural ("metallic glasses"), and without this the bigram misses entirely — leaving the
        // bare unigram to match something else ("glasses", the eyewear). Spelling rules, not a
        // lemmatiser: this layer is dictionary lookup, and a model guessing lemmas from context
        // would smuggle NLP into it. Tried only when the exact form misses, so an exact plural
        // surface in the pack still wins untouched.
        var inflected = false
        if candidates.isEmpty, let singular = ConceptTagger.singularised(span.map(\.normalised)) {
            candidates = store.candidates(for: singular)
            inflected = true
        }
        guard !candidates.isEmpty else { return nil }

        let scored = candidates
            .map { candidate in
                ScoredConcept(
                    qid: candidate.qid,
                    kind: candidate.kind,
                    confidence: confidence(
                        for: candidate,
                        span: span,
                        claimCount: candidates.count,
                        inflected: inflected
                    )
                )
            }
            .sorted { $0.confidence > $1.confidence }

        // The bar decides whether the SPAN is worth reporting, judged on its best reading. It
        // does not prune the readings inside a reported span.
        //
        // It used to, and that was wrong in a way only a long document showed: clustering runs
        // over whatever candidates survive, so a filter applied here changed which sense
        // `AmbiguityAnalysis.provisional` picked rather than merely admitting more spans.
        // "Jewish community" read as *Jewish community* at 0.70 and *qahal* at 0.60 — the same
        // words meaning different things depending on a display setting, which is not a decision
        // a threshold is entitled to make.
        //
        // A caller that wants to hide weak alternatives in a picker can filter `candidates`
        // itself; what it cannot do is recover a reading the tagger already discarded.
        guard let best = scored.first, best.confidence >= options.minimumConfidence else { return nil }

        return ConceptMatch(
            range: range,
            surfaceForm: surfaceForm,
            wordCount: span.count,
            candidates: scored
        )
    }

    // MARK: - Confidence

    /// How much to trust that this span names this concept.
    ///
    /// **Every input here is local to the span.** Nothing consults what the rest of the document
    /// is about, and that is the constraint the whole design turns on: preferring the reading
    /// whose ancestry fits the document's established threads is the divergence test with its
    /// sign flipped, so a tagger that used it would erase divergence by construction rather than
    /// measure it. `CONCEPT_TOPOLOGY.md`, "The trap".
    ///
    /// The weights below are a **starting calibration, not a measured one.** They encode four
    /// claims, in descending order of how confident I am in them:
    ///
    /// 1. A multi-word form is far less likely to be coincidental than a single word. This is the
    ///    one that carries most of the signal.
    /// 2. A form claimed by exactly one concept is better evidence than one claimed by several.
    /// 3. A canonical label is slightly better evidence than an alias.
    /// 4. A word capitalised where a sentence did not force it is more likely a name.
    ///
    /// (4) is the weakest and is confined to single words, where it is also the only thing that
    /// can lift one over the default bar. Sentence-initial capitals are not counted, because
    /// there the capital says nothing.
    private func confidence(for candidate: ConceptCandidate, span: [Word], claimCount: Int, inflected: Bool = false) -> Double {
        var score: Double
        switch span.count {
        case 1: score = 0.35
        case 2: score = 0.70
        default: score = 0.85
        }

        if candidate.kind == .alias { score *= 0.9 }
        // An inflection-matched form is one spelling rule away from what the author typed —
        // almost as good as exact, and it should not outscore an exact claim on the same span.
        if inflected { score *= 0.95 }
        if claimCount == 1 { score += 0.10 }
        if span.count == 1, let word = span.first, word.isCapitalised, !word.isSentenceInitial {
            score += 0.15
        }

        return min(1.0, score)
    }

    // MARK: - Words

    /// One word, with where it sat and the two facts the scorer needs about its shape.
    struct Word: Sendable {
        /// UTF-16 offsets into the original text.
        let range: Range<Int>
        let normalised: String
        let isCapitalised: Bool
        /// First word of the text, or the first after sentence-ending punctuation — where a
        /// capital is grammar rather than evidence.
        let isSentenceInitial: Bool
    }

    /// Split on anything that is not a letter, digit, apostrophe or intra-word hyphen.
    ///
    /// Hand-rolled rather than `NLTokenizer`: the ranges have to line up exactly with what the
    /// editor will attribute, the rules have to be the same on both platforms and in tests, and
    /// the store's normalisation has to agree with this splitting. A tokenizer that is cleverer
    /// about locale would be a liability at this layer, not an asset — it would disagree with the
    /// store about what a word is.
    static func words(in text: String) -> [Word] {
        var words: [Word] = []
        // (character, its UTF-16 offset) for the word being accumulated.
        var current: [(character: Character, offset: Int)] = []
        var offset = 0
        var sentenceBoundaryPending = true

        func isWordCharacter(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "'" || c == "\u{2019}" || c == "-"
        }

        /// An apostrophe or hyphen that ends up at the edge of a token is punctuation that
        /// happened to sit against a word — a quoted phrase, an em-dash typed as a hyphen. Trim
        /// it off both the token and its range, so a tagged span never includes a stray mark.
        func isEdgePunctuation(_ c: Character) -> Bool {
            c == "'" || c == "\u{2019}" || c == "-"
        }

        func flush() {
            defer { current = [] }
            var slice = current[...]
            while let first = slice.first, isEdgePunctuation(first.character) { slice = slice.dropFirst() }
            while let last = slice.last, isEdgePunctuation(last.character) { slice = slice.dropLast() }
            guard let first = slice.first, let last = slice.last else { return }

            let token = String(slice.map(\.character))
            let start = first.offset
            let end = last.offset + String(last.character).utf16.count

            words.append(
                Word(
                    range: start ..< end,
                    normalised: InMemoryConceptStore.normalise(token),
                    isCapitalised: token.first?.isUppercase ?? false,
                    isSentenceInitial: sentenceBoundaryPending
                )
            )
            sentenceBoundaryPending = false
        }

        for character in text {
            if isWordCharacter(character) {
                current.append((character, offset))
            } else {
                flush()
                if character == "." || character == "!" || character == "?" || character == "\n" {
                    sentenceBoundaryPending = true
                }
            }
            offset += String(character).utf16.count
        }
        flush()

        return words
    }

    // MARK: - Singular fallback

    /// The n-gram with its last word singularised by English spelling rules, or nil when the last
    /// word does not look plural. Last word only: English pluralises the head noun, and the head
    /// of a compound label sits at the end ("metallic glass**es**").
    static func singularised(_ tokens: [String]) -> String? {
        guard let last = tokens.last, let singular = singularWord(last) else { return nil }
        return (tokens.dropLast() + [singular]).joined(separator: " ")
    }

    private static func singularWord(_ word: String) -> String? {
        guard word.count > 3, word.hasSuffix("s") else { return nil }
        // Words that end in s without being plural — glass, virus, analysis.
        if word.hasSuffix("ss") || word.hasSuffix("us") || word.hasSuffix("is") { return nil }
        if word.hasSuffix("ies") { return String(word.dropLast(3)) + "y" }
        for suffix in ["sses", "ches", "shes", "xes", "zes", "oes"] where word.hasSuffix(suffix) {
            return String(word.dropLast(2))
        }
        return String(word.dropLast())
    }

    static func substring(of text: String, utf16Range: Range<Int>) -> String {
        let utf16 = text.utf16
        guard
            let start = utf16.index(utf16.startIndex, offsetBy: utf16Range.lowerBound, limitedBy: utf16.endIndex),
            let end = utf16.index(utf16.startIndex, offsetBy: utf16Range.upperBound, limitedBy: utf16.endIndex),
            start <= end
        else { return "" }
        // Decoding the code units rather than subscripting the String: a UTF-16 offset is not
        // guaranteed to land on a grapheme boundary, and `String.Index` would trap or round
        // where this substitutes a replacement character and carries on.
        return String(decoding: utf16[start ..< end], as: UTF16.self)
    }

    // MARK: - Stopwords

    /// Deliberately short. A long stopword list starts deleting words that are also concepts —
    /// *being*, *state*, *will*, *may* — and the ambiguity those cause is a thing to measure and
    /// surface, not to suppress before it can be seen. These are the closed-class words that
    /// carry no concept in any reading.
    public static let defaultStopwords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "but", "by", "for", "from", "had", "has",
        "have", "he", "her", "his", "i", "if", "in", "into", "is", "it", "its", "of", "on", "or",
        "she", "so", "than", "that", "the", "their", "them", "then", "there", "these", "they",
        "this", "those", "to", "was", "were", "which", "with", "you", "your",
    ]
}
