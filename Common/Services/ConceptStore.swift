//
//  ConceptStore.swift
//  Common
//
//  The on-device concept store: surface form → concept, and concept → its place in the subclass
//  hierarchy. Everything `CONCEPT_TOPOLOGY.md` describes reads from here.
//
//  Why on-device at all, when the server already has `concepts` and `concept_closure` tables:
//  the tagger runs while the author types and asks a question per n-gram, several per word. A
//  round trip per n-gram is not a slow version of this feature, it is a different feature. The
//  server's tables stay authoritative for anything cross-document; this is the subset that has to
//  answer inside a keystroke.
//
//  Those server tables are, as of this writing, **empty** — schema with no writer, no reader and
//  no route. So there is no "sync the subset down" story to write against yet, and the pack a
//  store loads is built out of band. The protocol is what keeps that from mattering: when the
//  server side grows a real corpus, a different `ConceptStore` conformance is the whole change.
//

import Foundation

// MARK: - The store

/// Every query the three readings need, and nothing else.
///
/// All synchronous. The latency budget is a keystroke, and an `async` surface here would push
/// every caller onto a task boundary for a dictionary lookup.
public protocol ConceptStore: Sendable {
    /// Concepts that could be named by `surfaceForm`. The form is normalised internally, so
    /// callers pass the text as it appears.
    ///
    /// Returning several is the normal case. The store does not rank them — ranking needs the
    /// surrounding text, which is the tagger's to see.
    func candidates(for surfaceForm: String) -> [ConceptCandidate]

    func concept(_ qid: String) -> Concept?

    /// Every ancestor of `qid` under `P279` (subclass of), mapped to the number of hops from
    /// `qid` to that ancestor. Includes `qid` itself at 0, which is what makes the lowest-common-
    /// ancestor join below a plain dictionary intersection.
    func ancestry(of qid: String) -> [String: Int]

    /// Hops from the nearest root down to `qid` — the **depth** reading: how specific the concept
    /// is, not how important it is.
    func depth(of qid: String) -> Int?

    /// The deepest ancestor `a` and `b` share, with its depth.
    func lowestCommonAncestor(_ a: String, _ b: String) -> (qid: String, depth: Int)?

    /// Path length from `a` to `b` through their lowest common ancestor — the **divergence**
    /// reading. `nil` when they share no ancestor at all, which in a complete hierarchy should
    /// not happen and in a partial pack routinely does.
    func distance(_ a: String, _ b: String) -> Int?
}

// MARK: - The pack a store loads

/// The on-disk form. Ships **parent edges**, not the transitive closure: the closure is derivable,
/// an order of magnitude larger, and the server only precomputes it because recursive CTEs cannot
/// meet a type-ahead budget in SQL. In memory that argument does not hold — a breadth-first walk
/// over an adjacency map at load time costs milliseconds, and the result is cached for the
/// process either way.
public struct ConceptPack: Sendable, Codable {
    public var version: Int
    public var concepts: [Entry]
    /// qid → its `P279` parents. A concept may have several; Wikidata is a lattice, not a tree.
    public var subclassOf: [String: [String]]

    public struct Entry: Sendable, Codable {
        public var qid: String
        public var label: String
        public var description: String?
        public var aliases: [String]?

        public init(qid: String, label: String, description: String? = nil, aliases: [String]? = nil) {
            self.qid = qid
            self.label = label
            self.description = description
            self.aliases = aliases
        }
    }

    public init(version: Int = 1, concepts: [Entry], subclassOf: [String: [String]]) {
        self.version = version
        self.concepts = concepts
        self.subclassOf = subclassOf
    }
}

// MARK: - In-memory implementation

/// A `ConceptStore` held entirely in memory, built from a `ConceptPack` at init.
///
/// **This is sized for a curated subset, not for Wikidata.** Roughly: 20k concepts with their
/// aliases and closure sit in a few MB and are fine on a phone; at 200k the closure alone runs to
/// tens of MB and this should become a SQLite-backed conformance instead. The protocol exists so
/// that swap does not reach any caller. Nothing here is a step toward holding the whole of
/// Wikidata on a device, which is not the plan.
public final class InMemoryConceptStore: ConceptStore {

    private let concepts: [String: Concept]
    /// Normalised surface form → the concepts that claim it.
    private let surfaceIndex: [String: [ConceptCandidate]]
    /// qid → ancestor → hops. Computed once at init.
    private let closure: [String: [String: Int]]
    /// qid → hops from the nearest root.
    private let depths: [String: Int]

    public init(pack: ConceptPack) {
        var concepts: [String: Concept] = [:]
        var surfaceIndex: [String: [ConceptCandidate]] = [:]
        concepts.reserveCapacity(pack.concepts.count)

        for entry in pack.concepts {
            concepts[entry.qid] = Concept(qid: entry.qid, label: entry.label, description: entry.description)

            // A concept's canonical label and its aliases both reach it, but they are not equally
            // good evidence, so the distinction is kept rather than flattened into one list.
            let forms: [(String, ConceptMatchKind)] =
                [(entry.label, .canonicalLabel)] + (entry.aliases ?? []).map { ($0, .alias) }

            for (form, kind) in forms {
                let key = InMemoryConceptStore.normalise(form)
                guard !key.isEmpty else { continue }
                // A canonical-label claim replaces an alias claim by the same concept; two
                // different concepts both claiming a form is ambiguity, and both are kept.
                if let existing = surfaceIndex[key]?.firstIndex(where: { $0.qid == entry.qid }) {
                    if kind == .canonicalLabel {
                        surfaceIndex[key]?[existing] = ConceptCandidate(qid: entry.qid, kind: .canonicalLabel)
                    }
                } else {
                    surfaceIndex[key, default: []].append(ConceptCandidate(qid: entry.qid, kind: kind))
                }
            }
        }

        self.concepts = concepts
        self.surfaceIndex = surfaceIndex

        let closure = InMemoryConceptStore.buildClosure(
            qids: concepts.keys,
            subclassOf: pack.subclassOf
        )
        self.closure = closure
        self.depths = InMemoryConceptStore.buildDepths(closure: closure, subclassOf: pack.subclassOf)
    }

    // MARK: Queries

    public func candidates(for surfaceForm: String) -> [ConceptCandidate] {
        surfaceIndex[InMemoryConceptStore.normalise(surfaceForm)] ?? []
    }

    public func concept(_ qid: String) -> Concept? { concepts[qid] }

    public func ancestry(of qid: String) -> [String: Int] { closure[qid] ?? [:] }

    public func depth(of qid: String) -> Int? { depths[qid] }

    public func lowestCommonAncestor(_ a: String, _ b: String) -> (qid: String, depth: Int)? {
        guard let ancestorsOfA = closure[a], let ancestorsOfB = closure[b] else { return nil }
        // The SQL in CONCEPT_TOPOLOGY.md, as a dictionary intersection: join the two ancestor
        // sets, take the deepest shared node. Iterating the smaller side keeps it proportional to
        // the shallower concept.
        let (smaller, larger) = ancestorsOfA.count <= ancestorsOfB.count
            ? (ancestorsOfA, ancestorsOfB) : (ancestorsOfB, ancestorsOfA)
        var best: (qid: String, depth: Int)?
        for (candidate, _) in smaller where larger[candidate] != nil {
            guard let d = depths[candidate] else { continue }
            if best == nil || d > best!.depth { best = (candidate, d) }
        }
        return best
    }

    public func distance(_ a: String, _ b: String) -> Int? {
        if a == b { return 0 }
        guard let ancestorsOfA = closure[a], let ancestorsOfB = closure[b] else { return nil }
        let (smaller, larger) = ancestorsOfA.count <= ancestorsOfB.count
            ? (ancestorsOfA, ancestorsOfB) : (ancestorsOfB, ancestorsOfA)
        // Path through the shared ancestor that minimises total hops. Deliberately *not* the
        // lowest common ancestor by depth: with multiple parents the deepest shared node is not
        // always on the shortest path, and distance is the thing being measured here.
        var best: Int?
        for (candidate, hopsFromSmaller) in smaller {
            guard let hopsFromLarger = larger[candidate] else { continue }
            let total = hopsFromSmaller + hopsFromLarger
            if best == nil || total < best! { best = total }
        }
        return best
    }

    // MARK: Building

    /// Lowercase, strip diacritics, collapse internal whitespace. Matches the server's FTS
    /// tokenizer setting (`unicode61 remove_diacritics 2`) so a form that matches here would
    /// match there.
    static func normalise(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Depth is the **shortest** path from a root down to the concept.
    ///
    /// With multiple parents there is no single answer. Shortest is the stable one: it reads a
    /// concept as no more specific than its most general reading, and it stops one long chain
    /// through an unrelated branch inflating everything below it. Taking the longest path instead
    /// is defensible and would say something slightly different — that a concept is as specific as
    /// its most specific derivation — but it is dominated by whichever branch happens to be most
    /// finely subdivided, which is an artefact of how much attention that corner of Wikidata has
    /// had rather than a property of the concept.
    ///
    /// This is open question 2 in `CONCEPT_TOPOLOGY.md`, and it is not settled by picking one:
    /// Wikidata's branches are not uniformly deep, so these numbers are **not safely comparable
    /// across branches**, and any absolute threshold built on them inherits that. Comparing depths
    /// within one document's threads is the defensible use.
    ///
    /// A root is a concept with no parents *in this pack*, so a partial pack's roots are its own
    /// frontier rather than Wikidata's. Depths from a subset are therefore relative to that subset
    /// — another reason they travel badly.
    private static func buildDepths(
        closure: [String: [String: Int]],
        subclassOf: [String: [String]]
    ) -> [String: Int] {
        func isRoot(_ qid: String) -> Bool { (subclassOf[qid] ?? []).isEmpty }
        return closure.mapValues { ancestors in
            let toRoots = ancestors.compactMap { ancestor, hops in isRoot(ancestor) ? hops : nil }
            // Every breadth-first walk terminates at parentless nodes, so `toRoots` is non-empty
            // unless the pack has a cycle at the top. Falling back to the furthest ancestor keeps
            // such a concept ordered sensibly against its neighbours rather than reporting 0.
            return toRoots.min() ?? ancestors.values.max() ?? 0
        }
    }

    /// Breadth-first from each concept up through `subclassOf`, recording hops. Cycles are
    /// possible in real Wikidata data and are handled by the visited set rather than trusted
    /// not to occur.
    private static func buildClosure(
        qids: some Collection<String>,
        subclassOf: [String: [String]]
    ) -> [String: [String: Int]] {
        var closure: [String: [String: Int]] = [:]
        closure.reserveCapacity(qids.count)

        for start in qids {
            var hops: [String: Int] = [start: 0]
            var frontier: [String] = [start]
            var distance = 0
            while !frontier.isEmpty {
                distance += 1
                var next: [String] = []
                for node in frontier {
                    for parent in subclassOf[node] ?? [] where hops[parent] == nil {
                        hops[parent] = distance
                        next.append(parent)
                    }
                }
                frontier = next
            }
            closure[start] = hops
        }
        return closure
    }
}
