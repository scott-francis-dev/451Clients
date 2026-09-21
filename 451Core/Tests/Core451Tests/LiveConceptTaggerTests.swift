import XCTest
@testable import Core451

/// Types a string one character at a time, the way the editor will drive this.
private func type(
    _ s: String,
    into live: LiveConceptTagger,
    after existing: String = ""
) -> [LiveConceptTagger.Update] {
    var updates: [LiveConceptTagger.Update] = []
    var buffer = existing
    for character in s {
        buffer.append(character)
        if let update = live.textDidChange(buffer, cursor: buffer.utf16.count) {
            updates.append(update)
        }
    }
    return updates
}

private func makeLive() -> LiveConceptTagger {
    LiveConceptTagger(tagger: ConceptTagger(store: InMemoryConceptStore(pack: testPack())))
}

final class LiveConceptTaggerTests: XCTestCase {

    // MARK: Cadence

    func testNothingIsReportedWhileAWordIsStillBeingTyped() {
        let live = makeLive()
        for (index, prefix) in ["g", "ge", "gen", "genet", "genetics"].enumerated() {
            XCTAssertNil(live.textDidChange(prefix, cursor: prefix.utf16.count),
                         "reported at keystroke \(index) — mid-word must be silent")
        }
    }

    func testAConceptIsTentativeUntilAWordFollowsIt() {
        let live = makeLive()
        // One character at a time, as the editor will drive it.
        XCTAssertTrue(type("genetics", into: live).isEmpty, "mid-word must be silent")

        // The space closes the word, but the next word could still extend it, so it is tentative
        // rather than drawn.
        let closed = live.textDidChange("genetics ", cursor: 9)
        XCTAssertEqual(closed?.appeared, [], "nothing is safe to draw yet")
        XCTAssertEqual(closed?.tentative.map(\.surfaceForm), ["genetics"])

        // One more word and nothing can swallow it.
        _ = type("matters", into: live, after: "genetics ")
        let settled = live.textDidChange("genetics matters ", cursor: 17)
        XCTAssertEqual(settled?.appeared.map(\.surfaceForm), ["genetics"])
    }

    func testTypingAWholeSentenceFlashesEachConceptExactlyOnce() {
        let live = makeLive()
        let updates = type("genetics and biology and contract law. Enough. ", into: live)
        let appeared = updates.flatMap(\.appeared).map(\.surfaceForm)
        XCTAssertEqual(appeared, ["genetics", "biology", "contract law"])
    }

    // MARK: The lookback window

    func testALongerFormWithdrawsTheShorterOneItSwallows() {
        // The case needs a pack where the shorter form is a PREFIX of the longer one, so that
        // typing left to right really does produce the short reading first. testPack()'s
        // "law" / "contract law" pair is the other way round — "contract" alone is not a
        // concept — so typing it never yields a reading to withdraw.
        let nested = ConceptPack(
            concepts: [
                .init(qid: "Q200", label: "New York"),
                .init(qid: "Q201", label: "New York City"),
                .init(qid: "Q202", label: "city"),
            ],
            subclassOf: ["Q201": ["Q200"], "Q200": ["Q202"]]
        )
        let live = LiveConceptTagger(tagger: ConceptTagger(store: InMemoryConceptStore(pack: nested)))

        _ = type("New York", into: live)
        let first = live.textDidChange("New York ", cursor: 9)
        XCTAssertEqual(first?.appeared, [], "the shorter reading must never be drawn")
        XCTAssertEqual(first?.tentative.map(\.surfaceForm), ["New York"])

        _ = type("City", into: live, after: "New York ")
        let second = live.textDidChange("New York City ", cursor: 14)
        XCTAssertEqual(second?.appeared, [], "still the trailing word")
        XCTAssertEqual(second?.tentative.map(\.surfaceForm), ["New York City"])

        // A following word settles the longer form. "New York" was never drawn, so there is
        // nothing to withdraw — which is the whole point of holding the trailing match back.
        _ = type("again", into: live, after: "New York City ")
        let third = live.textDidChange("New York City again ", cursor: 20)
        XCTAssertEqual(third?.appeared.map(\.surfaceForm), ["New York City"])
        XCTAssertEqual(third?.withdrawn, [])
        XCTAssertEqual(live.currentMatches.map(\.surfaceForm), ["New York City"])
    }

    func testAnUnchangedMatchIsNotReportedAgainWhenTheWindowPassesOverIt() {
        // The window re-tags three words back, so it recomputes matches it already had. Those
        // must not flash again — every word would pin otherwise.
        let live = makeLive()
        _ = type("genetics ", into: live)
        let updates = type("is a field of study. ", into: live)
        let repeats = updates.flatMap(\.appeared).filter { $0.surfaceForm == "genetics" }
        XCTAssertTrue(repeats.isEmpty, "genetics flashed again")
    }

    func testAThreeWordFormIsStillFoundThroughTheWindow() {
        let live = makeLive()
        let updates = type("genetics is a field of study. Enough. ", into: live)
        XCTAssertTrue(updates.flatMap(\.appeared).contains { $0.surfaceForm == "field of study" })
    }

    func testAWrongShorterReadingIsNeverDrawnOnTheWayToTheRightOne() {
        // Found by running the tagger over real prose. Typing "contract law" matches "contract"
        // the instant the space arrives, and that match reads `written contract`; "heavy metal"
        // goes through `heavy aircraft`. Reporting those immediately means the editor shows a
        // confident wrong reading and then takes it back, which is worse than showing nothing.
        // The real mechanism: "contract" is an ALIAS of `written contract`, so the single word
        // matches something plausible and wrong before the two-word form arrives to correct it.
        let nested = ConceptPack(
            concepts: [
                .init(qid: "Q1", label: "written contract", aliases: ["contract"]),
                .init(qid: "Q2", label: "contract law"),
                .init(qid: "Q3", label: "law"),
            ],
            subclassOf: ["Q1": ["Q3"], "Q2": ["Q3"]]
        )
        let live = LiveConceptTagger(tagger: ConceptTagger(store: InMemoryConceptStore(pack: nested)))
        let updates = type("contract law matters here ", into: live)
        let drawn = updates.flatMap(\.appeared).map(\.surfaceForm)
        XCTAssertFalse(drawn.contains("contract"),
                       "the superseded one-word reading must never reach the author")
        XCTAssertTrue(drawn.contains("contract law"), "the correct reading still arrives")
        XCTAssertTrue(updates.flatMap(\.withdrawn).isEmpty, "nothing drawn, nothing to retract")
    }

    // MARK: Ranges stay true under editing

    func testRangesStayCorrectAfterInsertingTextEarlier() {
        let live = makeLive()
        _ = type("genetics matters. ", into: live)
        let text = "Modern genetics matters. "
        _ = live.rescan(text)
        for match in live.currentMatches {
            XCTAssertEqual(ConceptTagger.substring(of: text, utf16Range: match.range), match.surfaceForm)
        }
    }

    func testAPasteIsReportedAsARescanRatherThanAFlashOfEverything() {
        // This paste ends mid-word, which on length alone looks exactly like typing one more
        // character into "law". It is the insertion's size that tells them apart.
        let live = makeLive()
        _ = type("genetics ", into: live)
        let update = live.textDidChange("genetics and biology and contract law", cursor: 37)
        XCTAssertEqual(update?.wasFullRescan, true)
        XCTAssertEqual(live.currentMatches.map(\.surfaceForm), ["genetics", "biology", "contract law"])
    }

    func testOneCharacterTypedIntoAWordIsStillSilent() {
        // The paste threshold must not make ordinary typing chatty.
        let live = makeLive()
        _ = type("genetics and biolog", into: live)
        XCTAssertNil(live.textDidChange("genetics and biology", cursor: 20))
    }

    func testDeletingTextRescansRatherThanGuessing() {
        let live = makeLive()
        _ = type("genetics and biology ", into: live)
        let update = live.textDidChange("genetics and ", cursor: 13)
        XCTAssertEqual(update?.wasFullRescan, true)
        XCTAssertEqual(live.currentMatches.map(\.surfaceForm), ["genetics"])
    }

    func testResetClearsState() {
        let live = makeLive()
        _ = type("genetics ", into: live)
        live.reset()
        XCTAssertTrue(live.currentMatches.isEmpty)
    }

    // MARK: Sentence scoping

    func testSentenceReturnsOnlyTheSentenceAroundTheOffset() {
        let text = "Genetics matters. Mercury is a metal. Biology is broad."
        XCTAssertEqual(LiveConceptTagger.sentence(containing: 20, in: text), "Mercury is a metal.")
        XCTAssertEqual(LiveConceptTagger.sentence(containing: 2, in: text), "Genetics matters.")
    }

    func testSentenceNeverReturnsTheWholeDocument() {
        let text = String(repeating: "A sentence here. ", count: 50)
        let sentence = LiveConceptTagger.sentence(containing: 400, in: text)
        XCTAssertEqual(sentence, "A sentence here.")
        XCTAssertLessThan(sentence.count, text.count / 10)
    }
}

final class AmbiguityAnalysisTests: XCTestCase {

    private let store = InMemoryConceptStore(pack: testPack())

    func testASingleReadingIsUnambiguous() {
        let analysis = store.ambiguity(of: [ScoredConcept(qid: "Q23", kind: .canonicalLabel, confidence: 1)])
        XCTAssertTrue(analysis.isUnambiguous)
        XCTAssertFalse(analysis.isCrossBranch)
    }

    func testTwoBranchesAreReportedAsCrossBranch() {
        // Q6 hangs off mammal, Q40 off abstract object — they meet only at the root.
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q6", kind: .canonicalLabel, confidence: 0.4),
            ScoredConcept(qid: "Q40", kind: .canonicalLabel, confidence: 0.4),
        ])
        XCTAssertTrue(analysis.isCrossBranch)
        XCTAssertEqual(analysis.clusters.count, 2)
    }

    func testAParentAndItsChildAreOneSense() {
        // biology and genetics are one hop apart: same sense, different specificity.
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q22", kind: .canonicalLabel, confidence: 0.5),
            ScoredConcept(qid: "Q23", kind: .canonicalLabel, confidence: 0.5),
        ])
        XCTAssertFalse(analysis.isCrossBranch)
        XCTAssertTrue(analysis.isWithinBranchOnly)
    }

    func testTheProvisionalReadingIsTheMostGeneralInTheBestCluster() {
        // Nothing has disambiguated, so prefer biology over genetics — over-specifying is a
        // claim the text has not made.
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q23", kind: .canonicalLabel, confidence: 0.5),
            ScoredConcept(qid: "Q22", kind: .canonicalLabel, confidence: 0.5),
        ])
        XCTAssertEqual(analysis.provisional?.qid, "Q22", "biology is the more general reading")
    }

    func testACandidateThePackDoesNotHoldClustersAlone() {
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q23", kind: .canonicalLabel, confidence: 0.5),
            ScoredConcept(qid: "Q999999", kind: .canonicalLabel, confidence: 0.5),
        ])
        XCTAssertEqual(analysis.clusters.count, 2, "unknown ancestry is not shared ancestry")
    }
}
