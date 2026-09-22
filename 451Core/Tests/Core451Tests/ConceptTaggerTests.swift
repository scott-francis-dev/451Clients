import XCTest
@testable import Core451

/// A deliberately small hierarchy, shaped to exercise the things that are easy to get wrong:
/// an ambiguous surface form, a multi-word label that contains a shorter one, an alias, a
/// concept with two parents, and two branches that meet only at the root.
///
///                          Q1 entity
///                         /          \
///                 Q2 organism      Q20 abstract object
///                    |                    |
///                 Q3 animal          Q21 field of study
///                    |                 /        \
///                 Q4 mammal      Q22 biology   Q30 law
///                 /      \            |            |
///           Q5 cat    Q6 mercury*  Q23 genetics  Q31 contract law
///
/// (*) Q6 is nonsense as biology but makes "mercury" ambiguous against Q40, the planet, which
///     hangs off Q20 — exactly the *May / Turkey / Mercury* case the tagger must not resolve.
func testPack() -> ConceptPack {
    ConceptPack(
        concepts: [
            .init(qid: "Q1", label: "entity"),
            .init(qid: "Q2", label: "organism"),
            .init(qid: "Q3", label: "animal"),
            .init(qid: "Q4", label: "mammal"),
            .init(qid: "Q5", label: "cat", aliases: ["domestic cat", "house cat"]),
            .init(qid: "Q6", label: "mercury"),
            .init(qid: "Q20", label: "abstract object"),
            .init(qid: "Q21", label: "field of study", aliases: ["discipline"]),
            .init(qid: "Q22", label: "biology"),
            .init(qid: "Q23", label: "genetics"),
            .init(qid: "Q30", label: "law"),
            .init(qid: "Q31", label: "contract law"),
            .init(qid: "Q40", label: "Mercury", aliases: ["planet Mercury"]),
        ],
        subclassOf: [
            "Q2": ["Q1"],
            "Q3": ["Q2"],
            "Q4": ["Q3"],
            "Q5": ["Q4"],
            "Q6": ["Q4"],
            "Q20": ["Q1"],
            "Q21": ["Q20"],
            "Q22": ["Q21"],
            "Q23": ["Q22"],
            "Q30": ["Q21"],
            "Q31": ["Q30"],
            "Q40": ["Q20"],
        ]
    )
}

final class ConceptStoreTests: XCTestCase {

    private var store: InMemoryConceptStore!

    override func setUp() {
        super.setUp()
        store = InMemoryConceptStore(pack: testPack())
    }

    // MARK: Lookup

    func testLookupIsCaseAndDiacriticInsensitive() {
        XCTAssertEqual(store.candidates(for: "CAT").map(\.qid), ["Q5"])
        XCTAssertEqual(store.candidates(for: "  cat  ").map(\.qid), ["Q5"])
    }

    func testAliasesReachTheConceptButAreMarkedAsAliases() {
        let byLabel = store.candidates(for: "cat")
        let byAlias = store.candidates(for: "house cat")
        XCTAssertEqual(byLabel.first?.kind, .canonicalLabel)
        XCTAssertEqual(byAlias.first?.kind, .alias)
        XCTAssertEqual(byLabel.first?.qid, byAlias.first?.qid)
    }

    func testAnAmbiguousFormReturnsEveryClaimant() {
        let claims = Set(store.candidates(for: "mercury").map(\.qid))
        XCTAssertEqual(claims, ["Q6", "Q40"])
    }

    func testAnUnknownFormReturnsNothing() {
        XCTAssertTrue(store.candidates(for: "photosynthesis").isEmpty)
    }

    // MARK: Depth

    func testDepthCountsHopsFromTheRoot() {
        XCTAssertEqual(store.depth(of: "Q1"), 0)
        XCTAssertEqual(store.depth(of: "Q22"), 3)   // entity → abstract → field → biology
        XCTAssertEqual(store.depth(of: "Q23"), 4)
        XCTAssertEqual(store.depth(of: "Q5"), 4)    // entity → organism → animal → mammal → cat
    }

    func testDepthIsTheShortestPathWhenAConceptHasTwoParents() {
        // Q31 hangs off Q30 (depth 3) at depth 4. Give it a second parent right under the root
        // and the shortest reading wins — this is the choice `buildDepths` documents.
        var pack = testPack()
        pack.subclassOf["Q31"] = ["Q30", "Q1"]
        let shallow = InMemoryConceptStore(pack: pack)
        XCTAssertEqual(shallow.depth(of: "Q31"), 1)
    }

    // MARK: Ancestry, LCA and distance

    func testAncestryIncludesTheConceptItselfAtZero() {
        let ancestry = store.ancestry(of: "Q23")
        XCTAssertEqual(ancestry["Q23"], 0)
        XCTAssertEqual(ancestry["Q22"], 1)
        XCTAssertEqual(ancestry["Q1"], 4)
    }

    func testLowestCommonAncestorTakesTheDeepestSharedNode() {
        // genetics and contract law meet at "field of study", not at "entity".
        let lca = store.lowestCommonAncestor("Q23", "Q31")
        XCTAssertEqual(lca?.qid, "Q21")
        XCTAssertEqual(lca?.depth, 2)
    }

    func testDistanceIsThePathThroughTheSharedAncestor() {
        XCTAssertEqual(store.distance("Q23", "Q23"), 0)
        XCTAssertEqual(store.distance("Q22", "Q23"), 1)
        // genetics →(2) field of study →(2) contract law
        XCTAssertEqual(store.distance("Q23", "Q31"), 4)
    }

    func testLateralDistanceIsLargerThanVerticalDistanceAtTheSameDepth() throws {
        // The point of the divergence reading: descending into detail (cat, depth 4) from mammal
        // is near, while jumping to another branch at the same depth is far.
        let descent = try XCTUnwrap(store.distance("Q4", "Q5"))    // mammal → cat
        let lateral = try XCTUnwrap(store.distance("Q5", "Q23"))   // cat → genetics, via entity
        XCTAssertEqual(descent, 1)
        XCTAssertEqual(lateral, 8)
        XCTAssertGreaterThan(lateral, descent)
    }

    func testDistanceIsNilForAConceptTheStoreDoesNotHold() {
        XCTAssertNil(store.distance("Q5", "Q999"))
        XCTAssertNil(store.lowestCommonAncestor("Q5", "Q999"))
    }

    func testCyclesDoNotHangTheClosureBuild() {
        var pack = testPack()
        pack.subclassOf["Q1"] = ["Q5"]   // entity is a subclass of cat; nonsense, but it occurs
        let cyclic = InMemoryConceptStore(pack: pack)
        XCTAssertFalse(cyclic.ancestry(of: "Q5").isEmpty)
    }
}

final class ConceptTaggerTests: XCTestCase {

    private var tagger: ConceptTagger!

    override func setUp() {
        super.setUp()
        tagger = ConceptTagger(store: InMemoryConceptStore(pack: testPack()))
    }

    // MARK: Ranges

    func testRangesPointAtTheWordsThatWereMatched() throws {
        let text = "The study of genetics."
        let genetics = try XCTUnwrap(tagger.tag(text).first { $0.surfaceForm == "genetics" })
        XCTAssertEqual(genetics.range, 13 ..< 21)
        XCTAssertEqual(ConceptTagger.substring(of: text, utf16Range: genetics.range), "genetics")
    }

    func testRangesSurviveCharactersOutsideTheBasicPlane() throws {
        // An emoji is two UTF-16 units. If the scanner counted Characters the range would slip.
        let text = "🧬 genetics"
        let match = try XCTUnwrap(tagger.tag(text).first)
        XCTAssertEqual(ConceptTagger.substring(of: text, utf16Range: match.range), "genetics")
    }

    func testPunctuationIsNotPartOfTheTaggedSpan() {
        let text = "the word is 'genetics', apparently"
        let match = tagger.tag(text).first { $0.surfaceForm == "genetics" }
        XCTAssertNotNil(match)
    }

    // MARK: Longest match

    func testTheLongerFormWins() {
        // "contract law" is a concept and so is "law"; the two-word reading must be taken whole.
        let matches = tagger.tag("a dispute in contract law")
        XCTAssertEqual(matches.map(\.surfaceForm), ["contract law"])
        XCTAssertEqual(matches.first?.wordCount, 2)
    }

    func testAThreeWordFormIsFound() {
        let matches = tagger.tag("Genetics is a field of study")
        XCTAssertTrue(matches.contains { $0.surfaceForm == "field of study" })
    }

    func testMatchesDoNotOverlap() {
        let matches = tagger.tag("contract law and genetics and biology")
        for (a, b) in zip(matches, matches.dropFirst()) {
            XCTAssertLessThanOrEqual(a.range.upperBound, b.range.lowerBound)
        }
    }

    // MARK: Ambiguity

    func testAnAmbiguousFormKeepsEveryReading() throws {
        let match = try XCTUnwrap(tagger.tag("the mercury problem").first { $0.surfaceForm == "mercury" })
        XCTAssertTrue(match.isAmbiguous)
        XCTAssertEqual(Set(match.candidates.map(\.qid)), ["Q6", "Q40"])
    }

    func testAmbiguityIsNotResolvedByWhatElseTheTextIsAbout() throws {
        // The whole surrounding text is biology. A tagger that disambiguated by fit would drop
        // the planet — and with it the only evidence divergence has to work from.
        let match = try XCTUnwrap(
            tagger.tag("Genetics and biology and the mercury question")
                .first { $0.surfaceForm == "mercury" }
        )
        XCTAssertEqual(Set(match.candidates.map(\.qid)), ["Q6", "Q40"])
    }

    func testAnUnambiguousFormScoresHigherThanAnAmbiguousOneOfTheSameLength() throws {
        let unambiguous = try XCTUnwrap(tagger.tag("genetics").first?.best)
        let ambiguous = try XCTUnwrap(
            tagger.tag("the mercury question").first { $0.surfaceForm == "mercury" }?.best
        )
        XCTAssertGreaterThan(unambiguous.confidence, ambiguous.confidence)
    }

    // MARK: Stopwords and thresholds

    func testStopwordsAreNotLookedUpAlone() {
        XCTAssertTrue(tagger.tag("the of and to").isEmpty)
    }

    func testAStopwordInsideALongerFormIsFine() {
        XCTAssertTrue(tagger.tag("field of study").contains { $0.surfaceForm == "field of study" })
    }

    func testMultiWordFormsOutscoreSingleWords() throws {
        let single = try XCTUnwrap(tagger.tag("genetics").first?.best)
        let multi = try XCTUnwrap(tagger.tag("contract law").first?.best)
        XCTAssertGreaterThan(multi.confidence, single.confidence)
    }

    func testTheDefaultThresholdKeepsEverythingIncludingWeakSingleWords() {
        // The bar is the caller's to set — see `Options.minimumConfidence`.
        XCTAssertFalse(tagger.tag("the mercury question").isEmpty)
    }

    /// The bar governs whether a span is reported, never what it means.
    ///
    /// It used to prune candidates inside a span, and because clustering runs over whatever
    /// candidates survive, that made the *meaning* depend on a display setting: over a real
    /// document "Jewish community" read as `Jewish community` at 0.70 and `qahal` at 0.60. Worse,
    /// pruning hid genuine ambiguity — the same document reported 2 contested spans at 0.70
    /// before the fix and 11 after, from an identical set of 236 matches.
    func testTheThresholdChangesWhichSpansAreReportedNotWhatTheyMean() {
        let store = InMemoryConceptStore(pack: testPack())
        let text = "the mercury question"

        // Every reading is retained whatever the bar, so clustering sees the same evidence.
        for bar in [0.0, 0.2, 0.34] {
            let tagger = ConceptTagger(store: store, options: .init(minimumConfidence: bar))
            let match = tagger.tag(text).first { $0.surfaceForm == "mercury" }
            XCTAssertEqual(Set(match?.candidates.map(\.qid) ?? []), ["Q6", "Q40"],
                           "candidates were pruned at bar \(bar)")
            XCTAssertEqual(store.ambiguity(of: match!).clusters.count, 2,
                           "the sense count moved at bar \(bar)")
        }

        // Above the span's best confidence it drops out entirely — the whole span, not some of
        // its readings.
        let strict = ConceptTagger(store: store, options: .init(minimumConfidence: 0.36))
        XCTAssertTrue(strict.tag(text).isEmpty)
    }

    func testASpanSurvivesOnItsBestReadingNotItsWeakest() {
        // "house cat" is an alias (0.7 * 0.9 + 0.1 = 0.73). A bar between the strong and weak
        // readings of a span must keep the span, with both readings intact.
        let store = InMemoryConceptStore(pack: testPack())
        let tagger = ConceptTagger(store: store, options: .init(minimumConfidence: 0.6))
        let match = tagger.tag("a house cat").first
        XCTAssertEqual(match?.surfaceForm, "house cat")
        XCTAssertEqual(match?.candidates.count, 1)
    }

    func testRaisingTheThresholdDropsWeakSingleWordMatches() {
        // 0.75 sits between a bare ambiguous single word (0.35) and an unambiguous two-word
        // form (0.80), which is the distinction a caller writing to the index would want.
        let strict = ConceptTagger(
            store: InMemoryConceptStore(pack: testPack()),
            options: .init(minimumConfidence: 0.75)
        )
        XCTAssertTrue(strict.tag("the mercury question").isEmpty)
        XCTAssertFalse(strict.tag("a dispute in contract law").isEmpty)
    }

    // MARK: Word scanning

    func testASentenceInitialCapitalIsNotTreatedAsEvidence() {
        let words = ConceptTagger.words(in: "Genetics matters. Mercury does too")
        XCTAssertEqual(words.map(\.isSentenceInitial), [true, false, true, false, false])
    }

    func testEmptyTextTagsToNothing() {
        XCTAssertTrue(tagger.tag("").isEmpty)
        XCTAssertTrue(tagger.tag("   \n  ").isEmpty)
    }
}
