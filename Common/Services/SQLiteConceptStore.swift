//
//  SQLiteConceptStore.swift
//  Common
//
//  A ConceptStore over the read-only pack that ships inside the app.
//

import Foundation
import SQLite3

/// Reads `concepts.sqlite` — built by `packbuild` on the corpus machine and bundled as a resource.
///
/// `InMemoryConceptStore` is the right shape for a few thousand concepts and the wrong one here.
/// The pack holds ~297k nodes, and its transitive closure is ~3M entries; as nested Swift
/// dictionaries that is hundreds of megabytes resident, which is the whole reason this exists.
/// So nothing is precomputed. An ancestry walk is a handful of indexed lookups against
/// `parents`, and at ten-ish hops that is microseconds — well inside the keystroke budget the
/// protocol's synchronous surface assumes.
///
/// ## What the pack contains, and what it does not
///
/// v1 ships the **interior** of the class hierarchy: the 296,866 nodes that are ever a parent,
/// out of 4,479,790 in Wikidata's `P279` graph. The leaves — individual asteroids, taxa,
/// villages — are absent, because including them measured at 512 MB against 35 MB and they
/// contribute nothing to depth, the sawtooth or divergence, which are about *position* in the
/// hierarchy. A leaf an author names is simply not tagged: no evidence rather than wrong
/// evidence. See `CONCEPT_TOPOLOGY.md`.
///
/// A node can be present in `parents` and absent from `concepts`, when Wikidata has no English
/// label for it. The chain has to stay whole or every walk beneath it truncates silently, so the
/// rung is kept and merely cannot be named — which is why `concept(_:)` returns an Optional and
/// callers must tolerate an unnameable ancestor.
///
/// ## The contract that is not checked anywhere
///
/// `surface.form` was normalised at build time by `ConceptPackBuilder.normalise`, and lookups
/// here normalise the caller's text with `InMemoryConceptStore.normalise`. **Those two must agree
/// byte for byte.** Nothing enforces it; a divergence makes every lookup miss and the pack look
/// sparse rather than broken. `init` therefore reads the `surface_normalisation` stamp out of the
/// pack's `meta` table and refuses a pack it does not recognise, which converts a silent failure
/// into a loud one.
public final class SQLiteConceptStore: ConceptStore, @unchecked Sendable {

    /// The normalisation this build knows how to match. Bumped only alongside a change to
    /// `InMemoryConceptStore.normalise` and to the builder.
    public static let supportedNormalisation = "lowercase+diacriticFold+collapseWhitespace"

    public enum Failure: Error, CustomStringConvertible {
        case cannotOpen(String)
        case notAPack(String)
        case normalisationMismatch(packSays: String, expected: String)

        public var description: String {
            switch self {
            case .cannotOpen(let path):
                return "concept pack could not be opened at \(path)"
            case .notAPack(let detail):
                return "file is not a concept pack: \(detail)"
            case .normalisationMismatch(let packSays, let expected):
                return """
                    concept pack was built with surface normalisation '\(packSays)' but this build \
                    matches '\(expected)'. Every lookup would miss. Rebuild the pack with a \
                    matching packbuild, or update InMemoryConceptStore.normalise.
                    """
            }
        }
    }

    private let db: OpaquePointer
    /// SQLite is opened serialized, but a *prepared statement* still cannot be stepped from two
    /// threads at once — it carries the cursor. One lock over the handful of statements is
    /// simpler than a pool and costs nothing at microsecond query times.
    private let lock = NSLock()

    private let surfaceQuery: OpaquePointer
    private let conceptQuery: OpaquePointer
    private let parentsQuery: OpaquePointer

    /// Ancestry is memoised: while someone types, the same concepts recur constantly, and the
    /// walk is pure over an immutable file. Bounded because an unbounded cache over 297k nodes
    /// would slowly become the in-memory closure this class exists to avoid.
    private var ancestryCache: [String: [String: Int]] = [:]
    private var depthCache: [String: Int] = [:]
    private let cacheLimit: Int

    // MARK: - Lifecycle

    public init(url: URL, cacheLimit: Int = 4096) throws {
        self.cacheLimit = cacheLimit

        var handle: OpaquePointer?
        // Read-only: the pack is a bundle resource and the bundle is not writable. Saying so
        // also stops SQLite creating journal files beside it. FULLMUTEX because callers may be
        // on any thread and the protocol makes no promises about which.
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw Failure.cannotOpen(url.path)
        }
        self.db = handle

        func prepare(_ sql: String) throws -> OpaquePointer {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK,
                  let statement
            else {
                throw Failure.notAPack(String(cString: sqlite3_errmsg(handle)))
            }
            return statement
        }

        do {
            surfaceQuery = try prepare("SELECT qid, kind FROM surface WHERE form = ?")
            conceptQuery = try prepare("SELECT label FROM concepts WHERE qid = ?")
            parentsQuery = try prepare("SELECT parent FROM parents WHERE qid = ?")
        } catch {
            sqlite3_close(handle)
            throw error
        }

        // Checked last, so a malformed file fails as "not a pack" rather than as a missing key.
        let stamp = try Self.metaValue("surface_normalisation", db: handle)
        guard let stamp else {
            sqlite3_close(handle)
            throw Failure.notAPack("meta.surface_normalisation is missing")
        }
        guard stamp == Self.supportedNormalisation else {
            sqlite3_close(handle)
            throw Failure.normalisationMismatch(packSays: stamp, expected: Self.supportedNormalisation)
        }
    }

    /// The bundled pack, if this build carries one.
    ///
    /// Searched rather than named, because `Common/` compiles into three places with three
    /// different bundles: the thesis app, Signator, and the Core451 package. `Bundle.module`
    /// would be the idiomatic answer and does not exist outside the package — it is generated by
    /// SwiftPM, so naming it here would break both app targets. `Bundle(for:)` works in all
    /// three, and `.main` covers the app case where resources are flattened into the executable's
    /// own bundle.
    public static func bundledPackURL(searching bundles: [Bundle]? = nil) -> URL? {
        var defaults: [Bundle] = []
        #if SWIFT_PACKAGE
        // SwiftPM puts a static library's resources in their own bundle, which `Bundle(for:)`
        // cannot reach — it returns whatever binary the class was linked into, which for a test
        // run is the test bundle. `Bundle.module` is generated only here, so it is only named
        // here; SWIFT_PACKAGE is defined by SwiftPM and by nothing Xcode does.
        defaults.append(Bundle.module)
        #endif
        defaults.append(Bundle(for: SQLiteConceptStore.self))
        defaults.append(.main)
        let candidates = bundles ?? defaults
        for bundle in candidates {
            if let url = bundle.url(forResource: "concepts", withExtension: "sqlite", subdirectory: "ConceptPack") {
                return url
            }
            if let url = bundle.url(forResource: "concepts", withExtension: "sqlite") {
                return url
            }
        }
        return nil
    }

    /// Opens the bundled pack. Returns nil when this build ships without one, which is a
    /// legitimate configuration — the pack is 63 MB and a build that does not tag concepts has no
    /// reason to carry it. Callers treat a nil store as "concept tagging is off", not as an error.
    ///
    /// Prefer `resolved()`. This stays because it is the bundle half of that search, and because
    /// a test that wants specifically the shipped pack should be able to ask for it.
    public static func bundled() -> SQLiteConceptStore? {
        guard let url = bundledPackURL() else { return nil }
        return try? SQLiteConceptStore(url: url)
    }

    /// Opens the best available pack: a downloaded one if present, otherwise whatever the build
    /// shipped with. This is what call sites should use.
    ///
    /// An installed pack wins so a download can supersede a stale bundled pack without a new
    /// build — the reason the pack is becoming a download at all. A *corrupt* installed pack does
    /// not win: `candidates()` is tried in order and a file that fails to open falls through to
    /// the next, so a bad download degrades to the shipped floor instead of taking tagging down
    /// with it.
    ///
    /// Still nil-returning, and that contract does not change. Nil means tagging is off, which is
    /// a state the editor already renders honestly rather than a failure to report.
    public static func resolved() -> SQLiteConceptStore? {
        for url in ConceptPackStore.candidates() {
            do {
                return try SQLiteConceptStore(url: url)
            } catch {
                // Named, because the silent version of this is the bug the stamp check exists to
                // prevent: a pack that opens but matches nothing looks like a sparse corpus.
                print("⚠️ [SQLiteConceptStore] rejected pack at \(url.path): \(error)")
                continue
            }
        }
        return nil
    }

    deinit {
        sqlite3_finalize(surfaceQuery)
        sqlite3_finalize(conceptQuery)
        sqlite3_finalize(parentsQuery)
        sqlite3_close(db)
    }

    /// Everything `packbuild` stamped into the pack: `schema_version`, `subset`, `built_at`,
    /// row counts. Worth surfacing in a diagnostics view — "which Wikidata is this app holding"
    /// is otherwise unanswerable from a running build.
    public func metadata() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: String] = [:]
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT key, value FROM meta", -1, &statement, nil) == SQLITE_OK
        else { return out }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let k = sqlite3_column_text(statement, 0),
                  let v = sqlite3_column_text(statement, 1) else { continue }
            out[String(cString: k)] = String(cString: v)
        }
        return out
    }

    private static func metaValue(_ key: String, db: OpaquePointer) throws -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = ?", -1, &statement, nil) == SQLITE_OK,
              let statement
        else { throw Failure.notAPack("no meta table") }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, key, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else {
            return nil
        }
        return String(cString: text)
    }

    // MARK: - ConceptStore

    public func candidates(for surfaceForm: String) -> [ConceptCandidate] {
        // The same normalisation the builder wrote the forms with — see the type's note.
        let form = InMemoryConceptStore.normalise(surfaceForm)
        guard !form.isEmpty else { return [] }

        lock.lock(); defer { lock.unlock() }
        defer { sqlite3_reset(surfaceQuery) }
        sqlite3_bind_text(surfaceQuery, 1, form, -1, Self.transient)

        var out: [ConceptCandidate] = []
        while sqlite3_step(surfaceQuery) == SQLITE_ROW {
            guard let qid = sqlite3_column_text(surfaceQuery, 0) else { continue }
            let kind: ConceptMatchKind = sqlite3_column_int(surfaceQuery, 1) == 0 ? .canonicalLabel : .alias
            out.append(ConceptCandidate(qid: String(cString: qid), kind: kind))
        }
        return out
    }

    public func concept(_ qid: String) -> Concept? {
        lock.lock(); defer { lock.unlock() }
        defer { sqlite3_reset(conceptQuery) }
        sqlite3_bind_text(conceptQuery, 1, qid, -1, Self.transient)
        guard sqlite3_step(conceptQuery) == SQLITE_ROW,
              let label = sqlite3_column_text(conceptQuery, 0)
        else { return nil }
        return Concept(qid: qid, label: String(cString: label))
    }

    public func ancestry(of qid: String) -> [String: Int] {
        lock.lock(); defer { lock.unlock() }
        return cachedAncestry(qid)
    }

    public func depth(of qid: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        if let cached = depthCache[qid] { return cached }
        let hops = cachedAncestry(qid)
        guard !hops.isEmpty else { return nil }
        // Shortest path to a root, matching `InMemoryConceptStore.buildDepths`. A root is a node
        // with no parents *in this pack* — so these depths are relative to the pack's own
        // frontier, and the v1 pack's frontier is the hierarchy's interior.
        let toRoots = hops.compactMap { ancestor, distance in parentCount(ancestor) == 0 ? distance : nil }
        let depth = toRoots.min() ?? hops.values.max() ?? 0
        if depthCache.count < cacheLimit { depthCache[qid] = depth }
        return depth
    }

    public func lowestCommonAncestor(_ a: String, _ b: String) -> (qid: String, depth: Int)? {
        lock.lock()
        let ancestorsOfA = cachedAncestry(a)
        let ancestorsOfB = cachedAncestry(b)
        lock.unlock()
        guard !ancestorsOfA.isEmpty, !ancestorsOfB.isEmpty else { return nil }

        let (smaller, larger) = ancestorsOfA.count <= ancestorsOfB.count
            ? (ancestorsOfA, ancestorsOfB) : (ancestorsOfB, ancestorsOfA)
        var best: (qid: String, depth: Int)?
        for (candidate, _) in smaller where larger[candidate] != nil {
            guard let d = depth(of: candidate) else { continue }
            if best == nil || d > best!.depth { best = (candidate, d) }
        }
        return best
    }

    public func distance(_ a: String, _ b: String) -> Int? {
        if a == b { return 0 }
        lock.lock()
        let ancestorsOfA = cachedAncestry(a)
        let ancestorsOfB = cachedAncestry(b)
        lock.unlock()
        guard !ancestorsOfA.isEmpty, !ancestorsOfB.isEmpty else { return nil }

        let (smaller, larger) = ancestorsOfA.count <= ancestorsOfB.count
            ? (ancestorsOfA, ancestorsOfB) : (ancestorsOfB, ancestorsOfA)
        var best: Int?
        for (candidate, hopsFromSmaller) in smaller {
            guard let hopsFromLarger = larger[candidate] else { continue }
            let total = hopsFromSmaller + hopsFromLarger
            if best == nil || total < best! { best = total }
        }
        return best
    }

    // MARK: - Walking

    /// Caller must hold `lock`.
    private func cachedAncestry(_ qid: String) -> [String: Int] {
        if let cached = ancestryCache[qid] { return cached }
        let walked = walkUp(from: qid)
        // A crude bound rather than an LRU: the access pattern while typing is a small working
        // set that turns over slowly, so evicting everything on overflow costs one rewalk each
        // and keeps the bookkeeping out of the hot path.
        if ancestryCache.count >= cacheLimit { ancestryCache.removeAll(keepingCapacity: true) }
        ancestryCache[qid] = walked
        return walked
    }

    /// Breadth-first up through `parents`, recording hops. Includes `qid` itself at 0 so the
    /// lowest-common-ancestor intersection is a plain dictionary join. Returns empty for a qid
    /// the pack does not hold, which is how a caller distinguishes "not in the pack" from "a
    /// root, with no ancestors" — a root still returns itself at 0.
    private func walkUp(from qid: String) -> [String: Int] {
        guard knows(qid) else { return [:] }
        var hops: [String: Int] = [qid: 0]
        var frontier: [String] = [qid]
        var distance = 0
        while !frontier.isEmpty {
            distance += 1
            var next: [String] = []
            for node in frontier {
                for parent in parents(of: node) where hops[parent] == nil {
                    hops[parent] = distance
                    next.append(parent)
                }
            }
            frontier = next
        }
        return hops
    }

    /// Whether the pack holds this node at all — as a child, as a parent, or as a named concept.
    /// A root appears only on the right-hand side of an edge, and an unlabelled node appears in
    /// no `concepts` row, so all three have to be asked.
    private func knows(_ qid: String) -> Bool {
        if parentCount(qid) > 0 { return true }
        var statement: OpaquePointer?
        let sql = """
            SELECT 1 WHERE EXISTS (SELECT 1 FROM parents WHERE parent = ?1)
                        OR EXISTS (SELECT 1 FROM concepts WHERE qid = ?1)
            """
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement
        else { return false }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, qid, -1, Self.transient)
        return sqlite3_step(statement) == SQLITE_ROW
    }

    private func parents(of qid: String) -> [String] {
        defer { sqlite3_reset(parentsQuery) }
        sqlite3_bind_text(parentsQuery, 1, qid, -1, Self.transient)
        var out: [String] = []
        while sqlite3_step(parentsQuery) == SQLITE_ROW {
            guard let text = sqlite3_column_text(parentsQuery, 0) else { continue }
            out.append(String(cString: text))
        }
        return out
    }

    private func parentCount(_ qid: String) -> Int {
        parents(of: qid).count
    }

    /// SQLITE_TRANSIENT — SQLite copies the bytes, because the Swift String backing them may be
    /// gone before the statement steps.
    static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
}
