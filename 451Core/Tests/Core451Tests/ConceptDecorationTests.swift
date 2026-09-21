import XCTest
@testable import Core451

final class ConceptDecorationTests: XCTestCase {

    private let store = InMemoryConceptStore(pack: testPack())
    private lazy var tagger = ConceptTagger(store: store)

    private func decorations(for text: String, confirmed: [Range<Int>: String] = [:]) -> [ConceptDecoration] {
        store.decorations(for: tagger.tag(text), confirmed: confirmed)
    }

    // MARK: States

    func testAnUncontestedReadingIsProvisionalAndNamed() throws {
        let decoration = try XCTUnwrap(decorations(for: "genetics matters").first)
        XCTAssertEqual(decoration.state, .provisional)
        XCTAssertEqual(decoration.qid, "Q23")
        XCTAssertEqual(decoration.label, "genetics")
        XCTAssertFalse(decoration.wantsAttention)
    }

    func testTwoSensesAreContestedAndDeliberatelyUnnamed() throws {
        // Q6 hangs off mammal, Q40 off abstract object. Showing either as though it were the
        // answer is exactly what this state exists to prevent.
        let decoration = try XCTUnwrap(decorations(for: "the mercury question").first)
        XCTAssertEqual(decoration.state, .contested(alternatives: 2))
        XCTAssertNil(decoration.qid, "a contested span must not display one sense as the answer")
        XCTAssertNil(decoration.label)
        XCTAssertTrue(decoration.wantsAttention)
    }

    func testOnlyTheContestedStateAsksForAttention() {
        let all = decorations(for: "genetics and biology and contract law and the mercury question")
        let shouting = all.filter(\.wantsAttention)
        XCTAssertEqual(shouting.count, 1, "only mercury is genuinely ambiguous")
        XCTAssertGreaterThan(all.count, 3)
    }

    func testAConfirmedReadingWinsOverWhatTheTaggerWouldSayNow() throws {
        // The author chose the planet. A later pack, or a better tagger, does not get to
        // overrule that silently.
        let text = "the mercury question"
        let match = try XCTUnwrap(tagger.tag(text).first { $0.surfaceForm == "mercury" })
        let decoration = try XCTUnwrap(
            decorations(for: text, confirmed: [match.range: "Q40"]).first { $0.range == match.range }
        )
        XCTAssertEqual(decoration.state, .confirmed)
        XCTAssertEqual(decoration.qid, "Q40")
        XCTAssertFalse(decoration.wantsAttention, "a decided span stops asking")
    }

    // MARK: The seam to the document

    func testConfirmationProducesTheAttributesTheSchemaAlreadyUses() throws {
        let decoration = try XCTUnwrap(decorations(for: "genetics matters").first)
        let confirmation = try XCTUnwrap(decoration.confirmation)
        XCTAssertEqual(confirmation.entityType, EntityKind.concept.rawValue)
        XCTAssertEqual(confirmation.entityPayload, .string("Q23"))
    }

    func testAContestedSpanHasNothingToConfirm() throws {
        let decoration = try XCTUnwrap(decorations(for: "the mercury question").first)
        XCTAssertNil(decoration.confirmation, "writing a guess would launder it into a fact")
    }

    /// The reason decoration is derived rather than stored: `RichTextCodec` reads any nonzero
    /// `.underlineStyle` back as author formatting, so a decoration living on the attributed
    /// string would be saved as underline the author never applied. Nothing here touches a run.
    func testDecorationsCarryNoCharacterFormatting() throws {
        let decoration = try XCTUnwrap(decorations(for: "genetics matters").first)
        // The type's whole surface: a range, a kind, a state, and what to call it. If a
        // formatting field ever appears here, the hazard above is back.
        XCTAssertEqual(decoration.range, 0 ..< 8)
        XCTAssertEqual(decoration.kind, .concept)
        XCTAssertNotNil(decoration.label)
    }

    func testRangesLineUpWithTheTextForDrawing() {
        let text = "a dispute in contract law"
        for decoration in decorations(for: text) {
            let drawn = ConceptTagger.substring(of: text, utf16Range: decoration.range)
            XCTAssertEqual(drawn, "contract law")
            XCTAssertEqual(decoration.nsRange.length, decoration.range.count)
        }
    }
}
