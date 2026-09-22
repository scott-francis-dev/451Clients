import XCTest
import SQLite3
@testable import Core451

/// Writes a pack with the schema `packbuild` emits, so these tests exercise the same contract the
/// real file carries — including the normalisation stamp the reader refuses to proceed without.
private func writePack(
    _ pack: ConceptPack,
    to url: URL,
    normalisation: String = SQLiteConceptStore.supportedNormalisation
) {
    var db: OpaquePointer?
    XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
    defer { sqlite3_close(db) }

    func exec(_ sql: String) {
        var error: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            XCTFail("sqlite: \(error.map { String(cString: $0) } ?? "?")")
            sqlite3_free(error)
        }
    }
    func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

    exec("""
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE concepts (qid TEXT PRIMARY KEY, label TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE parents (qid TEXT NOT NULL, parent TEXT NOT NULL, PRIMARY KEY (qid, parent)) WITHOUT ROWID;
        CREATE INDEX idx_parents_parent ON parents(parent);
        CREATE TABLE surface (form TEXT NOT NULL, qid TEXT NOT NULL, kind INTEGER NOT NULL, PRIMARY KEY (form, qid)) WITHOUT ROWID;
        """)
    exec("INSERT INTO meta VALUES ('schema_version','1'),('subset','skeleton'),('surface_normalisation',\(quote(normalisation)));")

    for entry in pack.concepts {
        exec("INSERT OR IGNORE INTO concepts VALUES (\(quote(entry.qid)), \(quote(entry.label)));")
        let form = InMemoryConceptStore.normalise(entry.label)
        exec("INSERT OR IGNORE INTO surface VALUES (\(quote(form)), \(quote(entry.qid)), 0);")
        for alias in entry.aliases ?? [] {
            let aliasForm = InMemoryConceptStore.normalise(alias)
            exec("INSERT OR IGNORE INTO surface VALUES (\(quote(aliasForm)), \(quote(entry.qid)), 1);")
        }
    }
    for (qid, parents) in pack.subclassOf {
        for parent in parents {
            exec("INSERT OR IGNORE INTO parents VALUES (\(quote(qid)), \(quote(parent)));")
        }
    }
}

final class SQLiteConceptStoreTests: XCTestCase {

    private var directory: URL!
    private var packURL: URL!
    private var store: SQLiteConceptStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("conceptpack-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        packURL = directory.appendingPathComponent("concepts.sqlite")
        writePack(testPack(), to: packURL)
        store = try SQLiteConceptStore(url: packURL)
    }

    override func tearDownWithError() throws {
        store = nil
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    // MARK: The contract that nothing else checks

    func testAPackBuiltWithADifferentNormalisationIsRefused() throws {
        let other = directory.appendingPathComponent("other.sqlite")
        writePack(testPack(), to: other, normalisation: "nfkd+casefold")
        XCTAssertThrowsError(try SQLiteConceptStore(url: other)) { error in
            guard case SQLiteConceptStore.Failure.normalisationMismatch = error else {
                return XCTFail("expected a normalisation mismatch, got \(error)")
            }
        }
    }

    func testAFileThatIsNotAPackIsRefused() throws {
        let junk = directory.appendingPathComponent("junk.sqlite")
        try Data("not a database".utf8).write(to: junk)
        XCTAssertThrowsError(try SQLiteConceptStore(url: junk))
    }

    func testMetadataIsReadableForDiagnostics() {
        XCTAssertEqual(store.metadata()["subset"], "skeleton")
        XCTAssertEqual(store.metadata()["schema_version"], "1")
    }

    // MARK: Parity with the in-memory store

    /// The strongest check available: two implementations over the same hierarchy must not
    /// disagree. If they do, one of the three readings would change meaning depending on which
    /// store a build happened to load.
    func testAgreesWithInMemoryStoreOnEveryQuery() throws {
        let memory = InMemoryConceptStore(pack: testPack())
        let qids = testPack().concepts.map(\.qid)

        for qid in qids {
            XCTAssertEqual(store.concept(qid)?.label, memory.concept(qid)?.label, "label \(qid)")
            XCTAssertEqual(store.depth(of: qid), memory.depth(of: qid), "depth \(qid)")
            XCTAssertEqual(store.ancestry(of: qid), memory.ancestry(of: qid), "ancestry \(qid)")
        }

        for a in qids {
            for b in qids {
                XCTAssertEqual(store.distance(a, b), memory.distance(a, b), "distance \(a)->\(b)")
                let mine = store.lowestCommonAncestor(a, b)
                let theirs = memory.lowestCommonAncestor(a, b)
                XCTAssertEqual(mine?.qid, theirs?.qid, "lca \(a),\(b)")
                XCTAssertEqual(mine?.depth, theirs?.depth, "lca depth \(a),\(b)")
            }
        }

        for form in ["cat", "CAT", "house cat", "mercury", "field of study", "nothing here"] {
            let mine = Set(store.candidates(for: form).map { "\($0.qid):\($0.kind.rawValue)" })
            let theirs = Set(memory.candidates(for: form).map { "\($0.qid):\($0.kind.rawValue)" })
            XCTAssertEqual(mine, theirs, "candidates for '\(form)'")
        }
    }

    // MARK: Behaviour the pack's shape forces

    func testAnUnlabelledNodeStaysInTheHierarchy() throws {
        // A rung Wikidata has no English label for: present in `parents`, absent from `concepts`.
        // The walk beneath it must not truncate.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(packURL.path, &db), SQLITE_OK)
        sqlite3_exec(db, "INSERT INTO parents VALUES ('Q5','Q900'); INSERT INTO parents VALUES ('Q900','Q1');", nil, nil, nil)
        sqlite3_close(db)

        let reopened = try SQLiteConceptStore(url: packURL)
        XCTAssertNil(reopened.concept("Q900"), "Q900 has no label")
        XCTAssertEqual(reopened.ancestry(of: "Q5")["Q900"], 1, "but it is still on the path")
        XCTAssertNotNil(reopened.depth(of: "Q900"))
    }

    func testAQidThePackDoesNotHoldReportsNothingRatherThanARoot() {
        XCTAssertTrue(store.ancestry(of: "Q999999").isEmpty)
        XCTAssertNil(store.depth(of: "Q999999"))
        XCTAssertNil(store.distance("Q5", "Q999999"))
    }

    func testARootIsDistinguishableFromAnAbsentNode() {
        // A root returns itself at 0; an absent node returns nothing at all.
        XCTAssertEqual(store.ancestry(of: "Q1"), ["Q1": 0])
        XCTAssertEqual(store.depth(of: "Q1"), 0)
    }

    // MARK: The tagger runs against it unchanged

    func testTheTaggerWorksOverTheSQLiteStore() {
        let tagger = ConceptTagger(store: store)
        let matches = tagger.tag("a dispute in contract law, and genetics")
        XCTAssertEqual(matches.map(\.surfaceForm), ["contract law", "genetics"])
    }

    func testRepeatedWalksAreCachedAndStillCorrect() {
        let first = store.ancestry(of: "Q23")
        let second = store.ancestry(of: "Q23")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first["Q1"], 4)
    }
}

/// Against the real pack, when this build carries one. Skipped rather than failed otherwise —
/// shipping without the pack is a legitimate configuration, and a test that fails on it would
/// make "concept tagging off" indistinguishable from "concept tagging broken".
final class BundledConceptPackTests: XCTestCase {

    private func requirePack() throws -> SQLiteConceptStore {
        try XCTSkipIf(SQLiteConceptStore.bundledPackURL() == nil, "no concept pack in this build")
        return try XCTUnwrap(SQLiteConceptStore.bundled())
    }

    func testThePackOpensAndSaysWhatItIs() throws {
        let meta = try requirePack().metadata()
        XCTAssertEqual(meta["schema_version"], "1")
        XCTAssertEqual(meta["subset"], "skeleton")
        XCTAssertEqual(meta["surface_normalisation"], SQLiteConceptStore.supportedNormalisation)
        XCTAssertGreaterThan(Int(meta["concepts"] ?? "0") ?? 0, 250_000)
    }

    func testARealAncestryWalkReachesMatter() throws {
        // chemical compound → pure substance → chemical substance → … → matter.
        let store = try requirePack()
        XCTAssertEqual(store.concept("Q11173")?.label, "chemical compound")
        let ancestry = store.ancestry(of: "Q11173")
        XCTAssertEqual(ancestry["Q79529"], 2, "chemical substance is two hops up")
        XCTAssertNotNil(ancestry["Q35758"], "matter is an ancestor")
    }

    func testDescendingIsNearerThanCrossingBranches() throws {
        // The divergence reading's whole premise, on real data: going deeper stays close,
        // jumping to an unrelated branch does not.
        let store = try requirePack()
        let descent = try XCTUnwrap(store.distance("Q11173", "Q79529"))   // compound → substance
        let lateral = try XCTUnwrap(store.distance("Q11173", "Q8434"))    // compound → agriculture
        XCTAssertGreaterThan(lateral, descent)
    }

    func testAliasesResolveOnRealData() throws {
        let store = try requirePack()
        XCTAssertFalse(store.candidates(for: "chemical compound").isEmpty)
    }

    /// A surface form shared between a concept the pack holds and one it does not resolves to the
    /// held reading alone — confidently, and sometimes wrongly. `mercury` is the case the design
    /// note used as its canonical ambiguity example, and in this pack it is not ambiguous at all:
    /// only the element (Q925) is present.
    ///
    /// **Why the planet is missing is not what it looks like.** Q308 is not a dropped P279 leaf;
    /// it is absent from the P279 graph entirely, because a planet is an *instance* of its class
    /// rather than a subclass of anything — it reaches the hierarchy through P31. So no setting of
    /// the leaf/interior dial brings it back, and `--include-leaves` would produce a 512 MB pack
    /// that still does not contain it. Instances are a separate population and a separate file.
    func testAnAbsentReadingCanRemoveAnAmbiguityRatherThanAMatch() throws {
        let store = try requirePack()
        XCTAssertNil(store.concept("Q308"), "the planet Mercury is a P31 instance, not in P279")
        let claims = store.candidates(for: "mercury")
        XCTAssertEqual(claims.count, 1, "and so 'mercury' reads as unambiguous, which it is not")
    }

    func testLookupsAreFastEnoughToRunWhileTyping() throws {
        let store = try requirePack()
        let forms = ["chemical compound", "bishop", "line", "matter", "education", "not a concept"]
        let started = Date()
        for _ in 0 ..< 1000 {
            for form in forms { _ = store.candidates(for: form) }
        }
        let perLookup = Date().timeIntervalSince(started) / 6000.0
        // Six n-grams per word at three-word lookahead; the budget is a keystroke.
        XCTAssertLessThan(perLookup, 0.0005, "\(perLookup * 1e6) µs per lookup")
        print("candidates(for:) — \(String(format: "%.1f", perLookup * 1e6)) µs/lookup")
    }
}

/// The ambiguity clustering, against the data the threshold was calibrated on.
final class RealAmbiguityTests: XCTestCase {

    private func requirePack() throws -> SQLiteConceptStore {
        try XCTSkipIf(SQLiteConceptStore.bundledPackURL() == nil, "no concept pack in this build")
        return try XCTUnwrap(SQLiteConceptStore.bundled())
    }

    /// `bishop` is the case that forced clustering rather than a single verdict: the pack holds
    /// the chess piece and the cleric under the identical canonical label, plus 26 clerical
    /// specialisations. One form, both kinds of ambiguity at once.
    func testTheChessBishopAndTheClericalBishopAreDifferentSenses() throws {
        let store = try requirePack()
        XCTAssertEqual(store.concept("Q134")?.label, "bishop")
        XCTAssertEqual(store.concept("Q29182")?.label, "bishop")

        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q134", kind: .canonicalLabel, confidence: 0.45),
            ScoredConcept(qid: "Q29182", kind: .canonicalLabel, confidence: 0.45),
        ])
        XCTAssertTrue(analysis.isCrossBranch, "a chess piece is not a cleric")
        XCTAssertEqual(analysis.clusters.count, 2)
    }

    func testClericalBishopVariantsAreOneSense() throws {
        // Latin Catholic and Protestant bishop both descend from "western bishop" — same sense,
        // different specificity, so narrowing between them from context is legitimate.
        let store = try requirePack()
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q102039658", kind: .alias, confidence: 0.4),
            ScoredConcept(qid: "Q102040941", kind: .alias, confidence: 0.4),
        ])
        XCTAssertFalse(analysis.isCrossBranch, "these are the same idea at two specificities")
    }

    func testTheWholeBishopFormSplitsIntoSensesWithTheChessPieceAloneInOne() throws {
        let store = try requirePack()
        let candidates = store.candidates(for: "bishop")
            .map { ScoredConcept(qid: $0.qid, kind: $0.kind, confidence: 0.45) }
        XCTAssertGreaterThan(candidates.count, 20, "the real pack has many claimants")

        let analysis = store.ambiguity(of: candidates)
        XCTAssertTrue(analysis.isCrossBranch)
        let chessCluster = analysis.clusters.first { $0.candidates.contains { $0.qid == "Q134" } }
        let chess = try XCTUnwrap(chessCluster)
        XCTAssertFalse(chess.candidates.contains { $0.qid == "Q29182" },
                       "the cleric must not land in the chess piece's sense")
    }

    func testTheProvisionalReadingPrefersTheGeneralOverTheSpecific() throws {
        let store = try requirePack()
        let analysis = store.ambiguity(of: [
            ScoredConcept(qid: "Q103140020", kind: .alias, confidence: 0.4),  // Ukrainian Greek Catholic
            ScoredConcept(qid: "Q102392295", kind: .alias, confidence: 0.4),  // Greek Catholic
        ])
        XCTAssertFalse(analysis.isCrossBranch)
        XCTAssertEqual(analysis.provisional?.qid, "Q102392295", "the less specific reading")
    }
}
