//
//  ResearchIndexContractTests.swift
//  Core451Tests
//
//  Pins the parts of the research-index contract and the pack store that would otherwise rot
//  silently — the wire shape of the dictionary keys, and the distinctions the API exists to
//  preserve.
//
//  Nothing here installs a pack. `ConceptPackStore.install(from:)` writes into the real
//  Application Support directory, and a test that succeeded would leave a file on the machine
//  running it. The refusal paths are testable precisely because they refuse *before* writing,
//  which is also the property worth pinning.
//

import XCTest
import Foundation
@testable import Core451

final class ResearchIndexContractTests: XCTestCase {

    // MARK: - Wire shape

    /// `[IndexTier: Double]` must encode as a JSON object, not as Swift's fallback flat array for
    /// non-String dictionary keys. The pipeline producing these is Python, and an alternating
    /// `["claim", 0.21, "abstract", 0.44]` array would be a hostile format to meet it with.
    func testTierKeyedDictionariesEncodeAsJSONObjects() throws {
        let evaluation = Evaluation(
            tierMatches: [.claim: .hamming(42, bits: 384), .abstract: .cosine(0.91)],
            entityOverlap: EntityOverlap(shared: [EntityID(qid: "Q11660")]),
            citations: nil,
            rank: 0.83
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try XCTUnwrap(String(data: try encoder.encode(evaluation), encoding: .utf8))

        // Tier names as object keys, each holding a TierMatch object — a struct value must not
        // break the CodingKeyRepresentable handling.
        XCTAssertTrue(json.contains("\"tierMatches\":{\"abstract\":{"), json)
        XCTAssertTrue(json.contains("\"claim\":{"), json)

        let back = try JSONDecoder().decode(Evaluation.self, from: Data(json.utf8))
        XCTAssertEqual(back.tierMatches[.claim]?.metric, .hamming)
        XCTAssertEqual(back.tierMatches[.claim]?.rawValue, 42)
        XCTAssertEqual(back.tierMatches[.abstract]?.metric, .cosine)
    }

    /// The defect that motivated `TierMatch`: Hamming is 0…384 and lower-is-nearer, cosine is
    /// −1…1 and higher-is-nearer, and a single "distance" field compared with `min()` returned
    /// the cosine and called it nearest. A Hamming of 42 over 384 bits is similarity 0.891; a
    /// cosine of 0.91 is 0.955. The claim tier is the closer *raw* hit on its own scale and the
    /// abstract tier is genuinely nearer once both are normalised — the point being that the
    /// comparison is only meaningful after normalisation, which is what the old shape could not
    /// express.
    func testMixedMetricsAreComparableOnlyThroughSimilarity() {
        let hamming = TierMatch.hamming(42, bits: 384)
        let cosine = TierMatch.cosine(0.91)

        XCTAssertEqual(hamming.similarity, 1.0 - 42.0 / 384.0, accuracy: 1e-12)
        XCTAssertEqual(cosine.similarity, 0.955, accuracy: 1e-12)

        // Raw values are on different scales and must never be compared directly.
        XCTAssertGreaterThan(hamming.rawValue, cosine.rawValue)
        XCTAssertLessThan(hamming.similarity, cosine.similarity)

        let evaluation = Evaluation(
            tierMatches: [.claim: hamming, .abstract: cosine],
            entityOverlap: EntityOverlap(shared: []),
            rank: 0.5
        )
        XCTAssertEqual(evaluation.bestMatch?.tier, .abstract)
        XCTAssertEqual(evaluation.bestSimilarity, cosine.similarity)

        // A perfect binary hit outranks any cosine, which the old min() could never report.
        let exact = Evaluation(
            tierMatches: [.claim: .hamming(0, bits: 384), .abstract: cosine],
            entityOverlap: EntityOverlap(shared: []),
            rank: 0.5
        )
        XCTAssertEqual(exact.bestMatch?.tier, .claim)
        XCTAssertEqual(exact.bestSimilarity, 1.0)
    }

    /// Same for the per-corpus, per-tier capability map, which is two dictionary levels deep.
    func testCapabilityStampsEncodePerCorpusPerTier() throws {
        let stamp = CollectionStamp(
            embeddingModel: "BAAI/bge-small-en-v1.5",
            dimension: 384,
            quantization: "binary",
            pooling: "cls+l2",
            int8Scale: nil,
            bitOrder: .msbFirst,
            vectorCount: 9_450_000
        )
        let capabilities = IndexCapabilities(
            collections: [.arxiv: [.claim: stamp]],
            surfaceNormalisation: SQLiteConceptStore.supportedNormalisation,
            citationIndexAvailable: false,
            isRemote: false
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try XCTUnwrap(String(data: try encoder.encode(capabilities), encoding: .utf8))
        XCTAssertTrue(json.contains("\"collections\":{\"arxiv\":{\"claim\":"), json)

        XCTAssertEqual(capabilities.installedCorpora, [.arxiv])
        XCTAssertEqual(capabilities.installedTiers(for: .arxiv), [.claim])
        XCTAssertTrue(capabilities.installedTiers(for: .pubmed).isEmpty)
    }

    /// An unknown corpus must not take the whole response down with it. This is why `Corpus` is a
    /// string wrapper and not a closed enum: the brief has news arriving later and third parties
    /// running their own pipelines.
    func testUnknownCorpusDecodesInsteadOfFailing() throws {
        let json = #"{"did":"did:451:0f9c","corpus":"patents","native":"US123456"}"#
        let id = try JSONDecoder().decode(ResultID.self, from: Data(json.utf8))
        XCTAssertEqual(id.corpus.rawValue, "patents")
        XCTAssertEqual(id.native, "US123456")
    }

    /// 5,988 built Wikipedia documents carry no native id. The address must still work, and two
    /// readings of the same document — one with its native id resolved, one without — must be the
    /// same result to a Set and to SwiftUI's ForEach.
    func testADocumentWithNoNativeIdIsStillAddressable() throws {
        let json = #"{"did":"did:451:abc123","corpus":"wikipedia"}"#
        let id = try JSONDecoder().decode(ResultID.self, from: Data(json.utf8))
        XCTAssertNil(id.native)
        XCTAssertEqual(id.did, "did:451:abc123")

        let withNative = ResultID(did: "did:451:abc123", corpus: .wikipedia, native: "Q42")
        XCTAssertEqual(id, withNative, "identity must be the DID alone")
        XCTAssertEqual(Set([id, withNative]).count, 1)
    }

    /// A query vector from the wrong model is refused rather than scored. Every distance it
    /// produced would be plausible and wrong.
    func testCollectionRefusesAVectorFromAnotherModel() {
        let stamp = CollectionStamp(
            embeddingModel: "BAAI/bge-small-en-v1.5",
            dimension: 384,
            quantization: "binary",
            pooling: "cls+l2",
            bitOrder: .msbFirst,
            vectorCount: 1
        )
        let right = QueryVector(values: [], model: "BAAI/bge-small-en-v1.5", dimension: 384, pooling: "cls+l2")
        let wrongModel = QueryVector(values: [], model: "all-MiniLM-L6-v2", dimension: 384, pooling: "cls+l2")
        let wrongDimension = QueryVector(values: [], model: "BAAI/bge-small-en-v1.5", dimension: 768, pooling: "cls+l2")
        // The case dimension agreement cannot catch: two 384-dim models on the same shortlist,
        // one pooling on CLS and one on the token mean.
        let wrongPooling = QueryVector(values: [], model: "BAAI/bge-small-en-v1.5", dimension: 384, pooling: "mean+l2")

        XCTAssertTrue(stamp.accepts(right))
        XCTAssertFalse(stamp.accepts(wrongModel))
        XCTAssertFalse(stamp.accepts(wrongDimension))
        XCTAssertFalse(stamp.accepts(wrongPooling))
    }

    // MARK: - Nil means "not measured"

    /// The distinction the whole contract is built around, at the one place it has already been
    /// defeated: a nil `CitationSignal` is "no citation index", and an installed index reporting
    /// zero is "nobody cited this". These must not collapse into each other.
    func testNilCitationSignalIsNotZeroCitations() throws {
        let absent = Evaluation(
            entityOverlap: EntityOverlap(shared: []),
            citations: nil,
            rank: 0.5
        )
        let presentButZero = Evaluation(
            entityOverlap: EntityOverlap(shared: []),
            citations: CitationSignal(citedByCount: 0, highlyCited: false),
            rank: 0.5
        )

        XCTAssertNil(absent.citations)
        XCTAssertEqual(presentButZero.citations?.citedByCount, 0)

        // And they must survive a round trip as different things.
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let absentBack = try decoder.decode(Evaluation.self, from: try encoder.encode(absent))
        let zeroBack = try decoder.decode(Evaluation.self, from: try encoder.encode(presentButZero))
        XCTAssertNil(absentBack.citations)
        XCTAssertNotNil(zeroBack.citations)
    }

    /// `matchedTiers` is a set because claim and abstract can both fire on one paper. Two results
    /// with the same `ResultID` would break `Identifiable`, and deduplicating without the set
    /// would lose which signal found it.
    func testOneResultCanCarryTwoMatchedTiers() {
        let result = IndexResult(
            id: ResultID(did: "did:451:a1", corpus: .arxiv, native: "2601.00001"),
            matchedTiers: [.claim, .abstract],
            title: "A paper",
            evaluation: Evaluation(
                tierMatches: [.claim: .cosine(0.81), .abstract: .cosine(0.63)],
                entityOverlap: EntityOverlap(shared: []),
                rank: 0.9
            )
        )
        XCTAssertEqual(result.matchedTiers, [.claim, .abstract])
        XCTAssertEqual(result.evaluation.bestMatch?.tier, .claim)
    }

    // MARK: - The provider's nil-versus-empty contract

    /// No index installed returns nil, never an empty array. An empty array means the index was
    /// asked and had nothing, and the margin column renders those two differently on purpose.
    func testProviderReturnsNilWhenNoIndexIsInstalled() async throws {
        ResearchIndexProvider.clear()
        XCTAssertFalse(ResearchIndexProvider.isInstalled)
        let articles = try await ResearchIndexProvider.relatedArticles(near: ["Q11660"])
        XCTAssertNil(articles)
    }

    /// The claim span becomes the sidebar's summary line — the claim tier's payoff, with no
    /// on-device model involved.
    func testResultMapsOntoARelatedArticleWithTheClaimAsSummary() {
        let result = IndexResult(
            id: ResultID(did: "did:451:a2", corpus: .arxiv, native: "2601.00002"),
            matchedTiers: [.claim],
            title: "Attention is all you need, again",
            claim: ClaimSpan(text: "We show that a linear attention variant matches softmax."),
            url: URL(string: "https://arxiv.org/abs/2601.00002"),
            evaluation: Evaluation(
                tierMatches: [.claim: .cosine(0.88)],
                entityOverlap: EntityOverlap(shared: [EntityID(qid: "Q11660")]),
                rank: 0.91
            )
        )

        let article = RelatedArticle(indexResult: result)
        XCTAssertEqual(article.id, "did:451:a2")
        XCTAssertEqual(article.summary, "We show that a linear attention variant matches softmax.")
        XCTAssertEqual(article.source, "arxiv")
        XCTAssertEqual(article.score, 0.91)
        XCTAssertEqual(article.qids, ["Q11660"])
    }

    // MARK: - Pack store refusals

    /// Install must validate before it writes. A file that is not a pack is refused, and nothing
    /// is moved into place — which is what keeps a working pack working when a download is bad.
    func testInstallingANonPackIsRefusedBeforeAnythingIsWritten() throws {
        let junk = FileManager.default.temporaryDirectory
            .appendingPathComponent("not-a-pack-\(UUID().uuidString).sqlite")
        try Data("this is not a database".utf8).write(to: junk)
        defer { try? FileManager.default.removeItem(at: junk) }

        let installedBefore = ConceptPackStore.installedPack()

        XCTAssertThrowsError(try ConceptPackStore.install(from: junk, move: false)) { error in
            guard case ConceptPackStore.Failure.rejected = error else {
                return XCTFail("expected .rejected, got \(error)")
            }
        }

        // The source survives — a refused install must not consume the candidate either.
        XCTAssertTrue(FileManager.default.fileExists(atPath: junk.path))
        XCTAssertEqual(
            ConceptPackStore.installedPack()?.path,
            installedBefore?.path,
            "a refused install changed what is installed"
        )
    }

    func testInstallingAMissingFileNamesTheMissingFile() {
        let nowhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("absent-\(UUID().uuidString).sqlite")

        XCTAssertThrowsError(try ConceptPackStore.install(from: nowhere)) { error in
            guard case ConceptPackStore.Failure.sourceMissing(let url) = error else {
                return XCTFail("expected .sourceMissing, got \(error)")
            }
            XCTAssertEqual(url.lastPathComponent, nowhere.lastPathComponent)
        }
    }

    /// An installed pack must be preferred over a bundled one, or a download could never
    /// supersede what a build shipped with — which is the entire reason the pack is becoming a
    /// download.
    func testInstalledPackWouldOutrankTheBundledOne() throws {
        let candidates = ConceptPackStore.candidates()
        guard let installed = ConceptPackStore.installedPack() else {
            // Nothing installed on this machine, which is the normal case. Then the only
            // candidate is whatever the build carries, and ordering is untestable here rather
            // than wrong.
            XCTAssertEqual(candidates.count, SQLiteConceptStore.bundledPackURL() == nil ? 0 : 1)
            return
        }
        XCTAssertEqual(candidates.first?.path, installed.path)
    }

    /// Every failure must say what went wrong in a sentence a person can act on. These are
    /// surfaced through `any Error` existentials in places, where a bare enum prints nothing.
    func testFailuresExplainThemselves() {
        XCTAssertTrue(
            ConceptPackStore.Failure.rejected("bad stamp").description.contains("bad stamp")
        )
        XCTAssertTrue(
            IndexError.corpusNotInstalled(.pubmed).description.contains("pubmed")
        )
        XCTAssertTrue(
            IndexError.incompatible(expected: "384", found: "768").description.contains("refused")
        )
    }
}
