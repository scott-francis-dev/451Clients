import Foundation
import XCTest
@testable import Core451

/// Words into 384 buckets, then unit length, stamped as bge-small: stands in for the model.
struct StubEmbedder: QueryEmbedding {
    var model = RemoteResearchIndex.model
    var pooling = RemoteResearchIndex.pooling
    var dimension = RemoteResearchIndex.dimension
    func embed(_ text: String) async throws -> [Float] {
        var v = [Float](repeating: 0, count: 384)
        for w in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
            var h: UInt64 = 1469598103934665603
            for b in w.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
            v[Int(h % 384)] += 1
        }
        if v.allSatisfy({ $0 == 0 }) { v[0] = 1 }
        let n = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return v.map { $0 / n }
    }
}

/// A 451serve, as far as the client can see one.
private let corporaJSON = """
{"corpora":[
 {"name":"arxiv","packID":"p","tiers":[{"name":"abstract","vectors":10,"rowsPerDocument":"one","isDefault":true},
                                       {"name":"claim","vectors":30,"rowsPerDocument":"many","isDefault":false}],
  "citations":false,"authority":false},
 {"name":"courtlistener","packID":"p","tiers":[{"name":"case","vectors":5,"rowsPerDocument":"one","isDefault":true}],
  "citations":true,"authority":true},
 {"name":"wiki-summary","packID":"p","tiers":[{"name":"abstract","vectors":7,"rowsPerDocument":"one","isDefault":true}],
  "citations":false,"authority":false}
],"skipped":[]}
"""

private func result(_ id: String, _ sim: Double, rank: Int = 1, title: String? = nil, claim: String? = nil) -> String {
    let t = title.map { "\"\($0)\"" } ?? "null"
    let c = claim.map { "\"\($0)\"" } ?? "null"
    return #"{"rank":\#(rank),"similarity":\#(sim),"hamming":40,"documentId":"\#(id)","externalId":"x-\#(id)","domain":"d","title":\#(t),"claim":\#(c)}"#
}

final class RemoteResearchIndexTests: XCTestCase {
    let base = URL(string: "http://127.0.0.1:8452")!
    /// (corpus, tier) → results JSON, for POSTs.
    var answers: [String: String] = [:]

    override func setUp() {
        super.setUp()
        MockURLProtocol.reset()
        answers = [:]
        MockURLProtocol.handler = { [unowned self] req in
            let path = req.url!.path
            func ok(_ s: String, _ status: Int = 200) -> (HTTPURLResponse, Data) {
                (HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil,
                                 headerFields: ["Content-Type": "application/json"])!, Data(s.utf8))
            }
            if path == "/v1/corpora" { return ok(corporaJSON) }
            if req.httpMethod == "POST", path.hasSuffix("/search") {
                let corpus = req.url!.pathComponents[3]
                let body = try JSONSerialization.jsonObject(with: MockURLProtocol.body(of: req)!) as! [String: Any]
                let tier = body["tier"] as! String
                guard let a = self.answers["\(corpus)/\(tier)"] else {
                    return ok(#"{"error":true,"reason":"no tier '\#(tier)' on \#(corpus)"}"#, 400)
                }
                return ok(#"{"corpus":"\#(corpus)","tier":"\#(tier)","candidates":1000,"pool":10,"results":[\#(a)],"entities":{"received":0,"used":false},"timing":{"searchMs":1,"authorityMs":0,"joinMs":0}}"#)
            }
            return ok(#"{"error":true,"reason":"not found"}"#, 404)
        }
    }

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    func index(embedder: (any QueryEmbedding)? = StubEmbedder()) -> RemoteResearchIndex {
        RemoteResearchIndex(base: base, embedder: embedder, session: MockURLProtocol.makeSession())
    }

    func posts() -> [(corpus: String, body: [String: Any])] {
        MockURLProtocol.recorded.filter { $0.httpMethod == "POST" }.map {
            ($0.url!.pathComponents[3],
             try! JSONSerialization.jsonObject(with: MockURLProtocol.body(of: $0)!) as! [String: Any])
        }
    }

    // MARK: - The draft stays here

    func testASentenceIsEmbeddedHereAndNeverSent() async throws {
        answers["arxiv/claim"] = result("did:451:a", 0.9, claim: "We show whales sing.")
        let draft = "Humpback whales sing songs that change every season"
        let r = try await index().search(IndexQuery(payload: .sentence(draft),
                                                    entities: [EntityID(qid: "Q7377")], tiers: [.claim],
                                                    corpora: [.arxiv], limit: 3))
        XCTAssertEqual(r.results.map(\.id.did), ["did:451:a"])

        let p = posts()
        XCTAssertEqual(p.count, 1)
        let vector = p[0].body["vector"] as! [String: Any]
        XCTAssertEqual(vector["model"] as? String, "BAAI/bge-small-en-v1.5")
        XCTAssertEqual(vector["pooling"] as? String, "cls+l2")
        XCTAssertEqual((vector["values"] as? [Double])?.count, 384)
        XCTAssertEqual(p[0].body["entities"] as? [String], ["Q7377"])
        XCTAssertEqual(p[0].body["limit"] as? Int, 3)
        // No word of the draft in any URL or body that left.
        for req in MockURLProtocol.recorded {
            let seen = (req.url!.absoluteString + String(decoding: MockURLProtocol.body(of: req) ?? Data(), as: UTF8.self)).lowercased()
            for word in ["humpback", "whales", "songs", "season"] { XCTAssertFalse(seen.contains(word), word) }
        }
    }

    func testWithoutAnEmbedderASentenceIsRefusedNotSent() async throws {
        do {
            _ = try await index(embedder: nil).search(IndexQuery(payload: .sentence("my unfinished draft")))
            XCTFail("sent")
        } catch IndexError.unavailable(let why) {
            XCTAssertTrue(why.contains("isn't sent as text"), why)
        }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testConceptsAloneAreRefusedUntilTheServerUsesThem() async throws {
        do {
            _ = try await index().search(IndexQuery(payload: .sentence(""), entities: [EntityID(qid: "Q11660")]))
            XCTFail("answered")
        } catch IndexError.unavailable(let why) {
            XCTAssertTrue(why.contains("concepts alone"), why)
        }
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testAVectorFromAnotherModelIsRefused() async throws {
        let v = QueryVector(values: [Float](repeating: 0.05, count: 384), model: "thenlper/gte-small",
                            dimension: 384, pooling: "mean+l2")
        do {
            _ = try await index().search(IndexQuery(payload: .vector(v)))
            XCTFail("sent")
        } catch IndexError.incompatible {}
        var wrong = StubEmbedder()
        wrong.pooling = "mean+l2"
        do {
            _ = try await index(embedder: wrong).search(IndexQuery(payload: .sentence("text")))
            XCTFail("sent")
        } catch IndexError.incompatible {}
        XCTAssertTrue(MockURLProtocol.recorded.isEmpty)
    }

    func testAGivenVectorGoesAsItIs() async throws {
        answers["arxiv/abstract"] = result("did:451:a", 0.8)
        let v = try await StubEmbedder().queryVector("already embedded")
        _ = try await index(embedder: nil).search(IndexQuery(payload: .vector(v), tiers: [.abstract], corpora: [.arxiv]))
        let sent = (posts()[0].body["vector"] as! [String: Any])["values"] as! [Double]
        XCTAssertEqual(sent.map { Float($0) }, v.values)
    }

    // MARK: - Corpora, tiers, merging

    func testNamesAndTiersMapToTheServers() async throws {
        answers["courtlistener/case"] = result("did:451:c", 0.7, title: "Roe")
        answers["wiki-summary/abstract"] = result("did:451:w", 0.75, title: "Whale")
        let r = try await index().search(IndexQuery(payload: .sentence("whale law"), tiers: [.abstract],
                                                    corpora: [.caselaw, .wikipedia]))
        XCTAssertEqual(Set(posts().map(\.corpus)), ["courtlistener", "wiki-summary"])
        XCTAssertEqual(Set(posts().map { $0.body["tier"] as! String }), ["case", "abstract"])
        // Two corpora: merged on similarity.
        XCTAssertEqual(r.results.map(\.id.did), ["did:451:w", "did:451:c"])
        XCTAssertEqual(r.results.map(\.id.corpus), [.wikipedia, .caselaw])
        XCTAssertEqual(r.results[1].id.native, "x-did:451:c")
        XCTAssertEqual(r.coverage.corporaSearched, [.caselaw, .wikipedia])
        XCTAssertTrue(r.coverage.citationIndexAvailable)
    }

    func testOnePaperFoundByClaimAndAbstractIsOneResult() async throws {
        answers["arxiv/abstract"] = [result("did:451:a", 0.80, rank: 1, title: "A"),
                                     result("did:451:b", 0.70, rank: 2, title: "B")].joined(separator: ",")
        answers["arxiv/claim"] = result("did:451:a", 0.88, title: "A", claim: "We prove it.")
        let r = try await index().search(IndexQuery(payload: .sentence("proof"), tiers: [.claim, .abstract],
                                                    corpora: [.arxiv]))
        XCTAssertEqual(r.results.map(\.id.did), ["did:451:a", "did:451:b"])
        let a = r.results[0]
        XCTAssertEqual(a.matchedTiers, [.claim, .abstract])
        XCTAssertEqual(a.claim?.text, "We prove it.")
        XCTAssertEqual(a.evaluation.rank, 0.88, accuracy: 1e-9)
        XCTAssertEqual(a.evaluation.tierMatches[.claim]?.metric, .cosine)
        XCTAssertEqual(a.evaluation.tierMatches[.abstract]?.rawValue ?? 0, 0.80, accuracy: 1e-9)
        XCTAssertTrue(a.evaluation.entityOverlap.shared.isEmpty)
        XCTAssertFalse(r.coverage.citationIndexAvailable)
    }

    func testOneCorpusKeepsTheServersOrder() async throws {
        // The server put the cited paper first although it's less similar (authority re-rank).
        answers["arxiv/abstract"] = [result("did:451:cited", 0.70, rank: 1), result("did:451:near", 0.90, rank: 2)]
            .joined(separator: ",")
        let r = try await index().search(IndexQuery(payload: .sentence("x"), tiers: [.abstract], corpora: [.arxiv]))
        XCTAssertEqual(r.results.map(\.id.did), ["did:451:cited", "did:451:near"])
    }

    func testMissingTiersAndCorporaAreReportedNotFailed() async throws {
        answers["arxiv/abstract"] = result("did:451:a", 0.8)
        let r = try await index().search(IndexQuery(payload: .sentence("x"), tiers: [.abstract, .paragraph],
                                                    corpora: [.arxiv, .pubmed]))
        XCTAssertEqual(r.coverage.corporaSearched, [.arxiv])
        XCTAssertEqual(r.coverage.tiersSearched, [.abstract])
        XCTAssertEqual(r.coverage.tiersRequestedButMissing, [.paragraph])
        XCTAssertEqual(posts().count, 1)
    }

    func testTheLimitIsTheWholeAnswers() async throws {
        answers["arxiv/abstract"] = (1...5).map { result("did:451:a\($0)", 0.9 - Double($0) / 100, rank: $0) }
            .joined(separator: ",")
        answers["wiki-summary/abstract"] = (1...5).map { result("did:451:w\($0)", 0.895 - Double($0) / 100, rank: $0) }
            .joined(separator: ",")
        answers["courtlistener/case"] = ""
        let r = try await index().search(IndexQuery(payload: .sentence("x"), tiers: [.abstract], limit: 4))
        XCTAssertEqual(Set(posts().map(\.corpus)), ["arxiv", "courtlistener", "wiki-summary"])
        XCTAssertEqual(r.results.map(\.id.did), ["did:451:a1", "did:451:w1", "did:451:a2", "did:451:w2"])
    }

    func testTopicMovementFromThePreviousVector() async throws {
        answers["arxiv/abstract"] = result("did:451:a", 0.8)
        let prev = try await StubEmbedder().queryVector("whales")
        let same = try await index().search(IndexQuery(payload: .sentence("whales"), previousVector: prev,
                                                       tiers: [.abstract], corpora: [.arxiv]))
        XCTAssertEqual(same.topicMovement?.distance ?? -1, 0, accuracy: 1e-5)
        XCTAssertNil(same.topicMovement?.reading)
        let none = try await index().search(IndexQuery(payload: .sentence("whales"), tiers: [.abstract], corpora: [.arxiv]))
        XCTAssertNil(none.topicMovement)
    }

    func testNoAnswerIsUnavailable() async throws {
        MockURLProtocol.handler = { _ in throw URLError(.timedOut) }
        do {
            _ = try await index().capabilities()
            XCTFail("answered")
        } catch IndexError.unavailable(let why) {
            XCTAssertTrue(why.contains("didn't answer"), why)
        }
    }

    func testAServerRefusalIsUnavailableWithItsReason() async throws {
        do {
            _ = try await index().search(IndexQuery(payload: .sentence("x"), tiers: [.abstract], corpora: [.arxiv]))
            XCTFail("answered")
        } catch IndexError.unavailable(let why) {
            XCTAssertTrue(why.contains("400") && why.contains("no tier"), why)
        }
    }

    // MARK: - Capabilities and citers

    func testCapabilitiesSayItIsRemote() async throws {
        let c = try await index().capabilities()
        XCTAssertTrue(c.isRemote)
        XCTAssertEqual(c.installedCorpora, [.arxiv, .caselaw, .wikipedia])
        XCTAssertEqual(c.installedTiers(for: .arxiv), [.abstract, .claim])
        XCTAssertEqual(c.collections[.arxiv]?[.claim]?.vectorCount, 30)
        let v = try await StubEmbedder().queryVector("x")
        XCTAssertTrue(c.collections[.caselaw]![.abstract]!.accepts(v))
        XCTAssertTrue(c.citationIndexAvailable)
        XCTAssertEqual(c.surfaceNormalisation, SQLiteConceptStore.supportedNormalisation)
        // Read once.
        _ = try await index().capabilities()
    }

    func testCitersMapAndA501IsUnavailable() async throws {
        let previous = MockURLProtocol.handler!
        MockURLProtocol.handler = { req in
            let path = req.url!.path
            if path == "/v1/corpora/courtlistener/documents/did:451:c/cited-by" {
                XCTAssertEqual(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value, "7")
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"""
                {"documentId":"did:451:c","title":"Roe","direction":"cited-by","total":1,
                 "results":[{"documentId":"did:451:d","externalId":"courtlistener:9","domain":"law","title":"Doe","citedBy":3}]}
                """#.utf8))
            }
            if path.hasPrefix("/v1/corpora/arxiv/") {
                return (HTTPURLResponse(url: req.url!, statusCode: 501, httpVersion: nil, headerFields: nil)!,
                        Data(#"{"error":true,"reason":"arxiv has no citation tier"}"#.utf8))
            }
            return try previous(req)
        }
        let refs = try await index().citers(of: ResultID(did: "did:451:c", corpus: .caselaw), limit: 7)
        XCTAssertEqual(refs.map(\.id.did), ["did:451:d"])
        XCTAssertEqual(refs.first?.title, "Doe")
        XCTAssertEqual(refs.first?.id.corpus, .caselaw)
        do {
            _ = try await index().citers(of: ResultID(did: "did:451:a", corpus: .arxiv), limit: 5)
            XCTFail("answered")
        } catch IndexError.unavailable(let why) {
            XCTAssertTrue(why.contains("501"), why)
        }
    }
}

/// Against a running 451serve with the real model: `RESEARCH_INDEX_LIVE_URL` (its base) and
/// `EMBED451_MODELS` (a directory with the `.mlpackage`, vocabulary and `compiled/`).
final class RemoteResearchIndexLiveTests: XCTestCase {
    func testTheRealModelAndServerAgree() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["RESEARCH_INDEX_LIVE_URL"], let base = URL(string: raw),
              let models = env["EMBED451_MODELS"] else {
            throw XCTSkip("RESEARCH_INDEX_LIVE_URL and EMBED451_MODELS unset")
        }
        let dir = URL(fileURLWithPath: models)
        let embedder = try await BundledQueryEmbedder(directory: dir, compiledCache: dir.appendingPathComponent("compiled"))
        // Lake's spinning disk: a cold query can take longer than the margin's 15 s.
        let index = RemoteResearchIndex(base: base, embedder: embedder, timeout: 120)
        let c = try await index.capabilities()
        XCTAssertTrue(c.isRemote)
        let corpus = try XCTUnwrap(c.installedCorpora.sorted { $0.rawValue < $1.rawValue }.first)
        let r = try await index.search(IndexQuery(payload: .sentence("quantum error correction with surface codes"),
                                                  tiers: [.abstract], corpora: [corpus], limit: 5))
        XCTAssertEqual(r.results.count, 5)
        XCTAssertGreaterThan(r.results[0].evaluation.rank, 0.5)
        print("live:", r.results.map { "\($0.evaluation.rank) \($0.title)" })
    }
}
