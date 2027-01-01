//
//  WritingHorizons.swift
//  thesis
//
//  The three horizons of `Documentation/WRITING_HORIZONS.md`, first cut: recency (three
//  paragraphs, ≥80 words), section (the current page), document (all pages). Computed on a
//  typing pause, never per keystroke; nominates the primary concept — the best orthogonal
//  lift — and sends the client to the server for corpus material filed under it.
//
//  What this deliberately is not: a disambiguator. Horizons read *resolved* tags. Nothing
//  here feeds back into what a word means.
//

import Foundation

@MainActor
final class WritingHorizonEngine {

    static let shared = WritingHorizonEngine()

    /// What the engine can see of the document, supplied by the editor view. Read through a
    /// closure so it is always current — the attributed strings are live references.
    struct Snapshot {
        var blocks: [DocumentBlock]
        var activeBlockId: UUID?
        var book: Book?
        var pageIndex: Int
    }

    private var provider: (() -> Snapshot?)?
    private let store = SQLiteConceptStore.resolved()
    private let service = ConceptContextService()

    /// Recency-window calibration, per WRITING_HORIZONS.md (decided 2026-09-25).
    private let paragraphWindow = 3
    private let wordFloor = 80
    /// Same convergence calibration as the block-level themes.
    private let near = 10

    func configure(provider: @escaping () -> Snapshot?) {
        self.provider = provider
        documentTagCache = nil
    }

    // MARK: - Input from the active block

    private var latest: (text: String, caret: Int, decorations: [ConceptDecoration])?
    private var computeTask: Task<Void, Never>?

    /// Called by `BlockConceptTagging` on every decoration refresh. Debounced: the horizons run
    /// when the author pauses, not while they type.
    func noteActiveBlock(text: String, caret: Int, decorations: [ConceptDecoration]) {
        latest = (text, caret, decorations)
        computeTask?.cancel()
        computeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled else { return }
            self?.compute()
        }
    }

    // MARK: - The horizons

    private func compute() {
        guard let store else {
            ConceptTagLog.log("horizons: no store — engine off")
            return
        }
        guard let latest else { return }
        guard let snapshot = provider?() else {
            ConceptTagLog.log("horizons: no document snapshot — configure() never ran?")
            return
        }

        let recency = recencyQids(latest: latest, snapshot: snapshot)
        guard !recency.isEmpty else {
            ConceptTagLog.log("horizons: recency window empty (caret \(latest.caret), \(latest.decorations.count) decoration(s)) — no primary")
            ConceptTrail.shared.setPrimary(nil)
            return
        }
        let section = sectionQids(latest: latest, snapshot: snapshot)
        let document = section.union(documentQids(snapshot: snapshot))

        // The outer horizons as one merged ancestor field: ancestor qid → fewest hops from any
        // outer concept. Alignment is membership in this field within `near`.
        var outerField: [String: Int] = [:]
        for qid in document.prefix(80) {
            for (ancestor, hops) in ancestryCached(qid) where hops < (outerField[ancestor] ?? Int.max) {
                outerField[ancestor] = hops
            }
        }

        let primary = nominate(recency: recency, outerField: outerField, store: store)
        ConceptTrail.shared.setPrimary(primary)

        if let primary {
            ConceptTagLog.log("horizons: recency \(recency.count) → primary \(primary.qid) \"\(primary.label)\" (\(primary.posture == .deepening ? "deepening" : "new thread"))")
            fetchContext(for: primary)
            fetchRelated(for: primary, recency: recency,
                         window: recencyText(latest: latest, snapshot: snapshot))
        } else {
            ConceptTagLog.log("horizons: recency \(recency.count) concept(s) but no candidate cleared depth ≥ 2 — no primary")
            ConceptTrail.shared.setContext([], status: .idle)
        }
    }

    /// The best orthogonal lift: deepest recency theme that aligns with the outer horizons;
    /// failing alignment, the deepest theme presented as an introduction in progress.
    private func nominate(
        recency: [String],
        outerField: [String: Int],
        store: SQLiteConceptStore
    ) -> ConceptTrail.Primary? {

        func aligned(_ qids: [String]) -> Bool {
            for qid in qids {
                for (ancestor, hops) in ancestryCached(qid) {
                    // Meeting at a root is not alignment — same rule as semanticDistance.
                    guard (depthCached(ancestor) ?? 0) >= 2 else { continue }
                    if let outerHops = outerField[ancestor], hops + outerHops <= near { return true }
                }
            }
            return false
        }

        // Cluster the recency window — but paths only count when they run through an ancestor
        // that means something (depth ≥ 2). Without that, everything meets everything at the
        // pack's roots within ten hops, the window collapses into one mega-cluster whose shared
        // ancestor is "entity", and the nominator starves (observed 2026-09-30).
        var clusters: [[String]] = []
        outer: for qid in recency.prefix(16) {
            for index in clusters.indices {
                if clusters[index].contains(where: { (semanticDistance(qid, $0) ?? Int.max) <= near }) {
                    clusters[index].append(qid)
                    continue outer
                }
            }
            clusters.append([qid])
        }

        // Candidates: multi-member clusters named by their deepest shared ancestor, and single
        // concepts standing for themselves. Deepest first — specificity is where the author is.
        struct Candidate {
            let qid: String
            let depth: Int
            let members: [String]
        }
        var candidates: [Candidate] = []
        for cluster in clusters {
            if cluster.count >= 2,
               let (ancestor, depth) = deepestCommonAncestor(of: cluster), depth >= 2 {
                candidates.append(Candidate(qid: ancestor, depth: depth, members: cluster))
                continue
            }
            // A lone concept, or a cluster whose shared ancestor is too shallow to name: the
            // deepest member stands for itself rather than the whole group vanishing.
            let deepest = cluster
                .compactMap { qid in depthCached(qid).map { (qid, $0) } }
                .max { $0.1 < $1.1 }
            if let (qid, depth) = deepest, depth >= 2 {
                candidates.append(Candidate(qid: qid, depth: depth, members: [qid]))
            }
        }
        candidates.sort { $0.depth > $1.depth }
        guard !candidates.isEmpty else { return nil }

        // Deepest aligned theme wins; with none aligned, the deepest theme is an introduction —
        // not noise, the align-or-distinguish moment the stage exists to assist.
        let winner = candidates.first(where: { aligned($0.members) }) ?? candidates[0]
        let posture: ConceptTrail.Primary.Posture =
            aligned(winner.members) ? .deepening : .introducing

        return ConceptTrail.Primary(
            qid: winner.qid,
            label: store.concept(winner.qid)?.label ?? winner.qid,
            chain: hierarchyChain(for: winner.qid),
            posture: posture,
            members: winner.members
                .filter { $0 != winner.qid }
                .compactMap { store.concept($0)?.label }
        )
    }

    // MARK: - Windows

    /// Concepts in the last three paragraphs (≥80 words) before the caret: the active block's
    /// resolved decorations inside the window, plus earlier blocks' confirmed tags when the
    /// window has to reach back past the block boundary.
    private func recencyQids(
        latest: (text: String, caret: Int, decorations: [ConceptDecoration]),
        snapshot: Snapshot
    ) -> [String] {
        let window = windowStart(in: latest.text, caret: latest.caret)

        var qids: [String] = []
        for decoration in latest.decorations {
            if case .contested = decoration.state { continue }
            guard let qid = decoration.qid, decoration.range.lowerBound >= window.start else { continue }
            qids.append(qid)
        }

        // Word floor unmet inside the block: pull earlier text blocks whole until it is.
        if window.words < wordFloor,
           let activeIndex = snapshot.blocks.firstIndex(where: { $0.id == snapshot.activeBlockId }) {
            var words = window.words
            for block in snapshot.blocks[..<activeIndex].reversed() {
                guard words < wordFloor, case .text(_, let content) = block else { continue }
                qids.append(contentsOf: confirmedQids(in: content))
                words += content.string.split(whereSeparator: \.isWhitespace).count
            }
        }

        var seen = Set<String>()
        return qids.filter { seen.insert($0).inserted }
    }

    /// The recency window's text, for the research index: the same span `recencyQids` reads —
    /// the active block back to the window start, reaching into earlier text blocks while the
    /// word floor is unmet. Cut at 2,000 characters from the caret end: the model reads 512
    /// tokens, and the nearest words are the ones that matter.
    private func recencyText(
        latest: (text: String, caret: Int, decorations: [ConceptDecoration]),
        snapshot: Snapshot
    ) -> String {
        let window = windowStart(in: latest.text, caret: latest.caret)
        let units = Array(latest.text.utf16)
        let caret = min(max(latest.caret, 0), units.count)
        var parts = [String(decoding: units[min(window.start, caret)..<caret], as: UTF16.self)]
        if window.words < wordFloor,
           let activeIndex = snapshot.blocks.firstIndex(where: { $0.id == snapshot.activeBlockId }) {
            var words = window.words
            for block in snapshot.blocks[..<activeIndex].reversed() {
                guard words < wordFloor, case .text(_, let content) = block else { continue }
                parts.insert(content.string, at: 0)
                words += content.string.split(whereSeparator: \.isWhitespace).count
            }
        }
        return String(parts.joined(separator: "\n").suffix(2_000))
    }

    /// UTF-16 offset where the recency window begins, and the words it holds: walk paragraph
    /// starts backward from the caret until both the paragraph count and the word floor are
    /// satisfied, or the block starts.
    private func windowStart(in text: String, caret: Int) -> (start: Int, words: Int) {
        let units = Array(text.utf16)
        let caret = min(max(caret, 0), units.count)

        var paragraphStarts: [Int] = [0]
        for index in 0..<caret where units[index] == 10 {   // "\n"
            paragraphStarts.append(index + 1)
        }

        var startIndex = max(0, paragraphStarts.count - paragraphWindow)
        func words(from start: Int) -> Int {
            let window = String(decoding: units[paragraphStarts[start]..<caret], as: UTF16.self)
            return window.split(whereSeparator: \.isWhitespace).count
        }
        while startIndex > 0, words(from: startIndex) < wordFloor {
            startIndex -= 1
        }
        return (paragraphStarts[startIndex], words(from: startIndex))
    }

    /// The section horizon, v1: the current page. All confirmed tags on its text blocks, plus
    /// the active block's resolved live decorations.
    private func sectionQids(
        latest: (text: String, caret: Int, decorations: [ConceptDecoration]),
        snapshot: Snapshot
    ) -> Set<String> {
        var qids = Set<String>()
        for block in snapshot.blocks {
            guard case .text(_, let content) = block else { continue }
            qids.formUnion(confirmedQids(in: content))
        }
        for decoration in latest.decorations {
            if case .contested = decoration.state { continue }
            if let qid = decoration.qid { qids.insert(qid) }
        }
        return qids
    }

    /// The document horizon: every page's confirmed tags. Other pages are decoded once per
    /// editor session and cached — staleness across page-hopping is open question 6 in
    /// WRITING_HORIZONS.md, accepted for now.
    private var documentTagCache: Set<String>?
    private func documentQids(snapshot: Snapshot) -> Set<String> {
        if let cached = documentTagCache { return cached }
        var qids = Set<String>()
        if let book = snapshot.book {
            for (index, page) in book.pages.enumerated() where index != snapshot.pageIndex {
                guard let doc = try? RichTextCodec.decodeJSON(page.richTextJSON) else { continue }
                for (_, run) in doc.taggedRuns(kind: .concept) {
                    if case .string(let qid)? = run.attrs.entityPayload { qids.insert(qid) }
                }
            }
        }
        documentTagCache = qids
        return qids
    }

    /// Confirmed concept tags on an attributed string — the same attributes `confirm(qid:for:)`
    /// writes and `RichTextCodec` persists.
    private func confirmedQids(in content: NSAttributedString) -> [String] {
        var qids: [String] = []
        let full = NSRange(location: 0, length: content.length)
        content.enumerateAttribute(.entityType, in: full) { value, range, _ in
            guard (value as? String) == EntityKind.concept.rawValue,
                  let payloadString = content.attribute(
                      .entityPayload, at: range.location, effectiveRange: nil
                  ) as? String,
                  let data = payloadString.data(using: .utf8),
                  let payload = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .string(let qid) = payload
            else { return }
            qids.append(qid)
        }
        return qids
    }

    // MARK: - The server leg

    private var contextCache: [String: [ConceptContextItem]] = [:]
    private var contextCooldown: [String: Date] = [:]
    private var fetchTask: Task<Void, Never>?

    /// Ask the corpus what it holds for the primary concept and its members. Failure means "no
    /// corpus right now" — the stage says so quietly and a cooldown stops retry storms; writing
    /// is never interrupted by a network problem.
    private func fetchContext(for primary: ConceptTrail.Primary) {
        // No once-per-concept guard: the cache answers repeats that succeeded, the cooldown
        // paces repeats that failed. (The guard this replaces meant one call per concept per
        // app run — a writer who stays on one topic saw the blip exactly once, i.e. never.)
        if let cached = contextCache[primary.qid] {
            ConceptTagLog.log("horizons: corpus cache hit for \(primary.qid)")
            ConceptTrail.shared.setContext(cached, status: cached.isEmpty ? .empty : .loaded)
            return
        }
        if let until = contextCooldown[primary.qid], until > Date() {
            ConceptTagLog.log("horizons: \(primary.qid) in failure cooldown — not calling")
            ConceptTrail.shared.setContext([], status: .unavailable)
            return
        }
        ConceptTagLog.log("horizons: calling corpus for \(primary.qid)")

        fetchTask?.cancel()
        ConceptTrail.shared.setContext([], status: .loading)
        ConceptTrail.shared.noteServerCall()
        fetchTask = Task { [weak self] in
            do {
                let items = try await ConceptContextService().context(for: [primary.qid])
                guard !Task.isCancelled else { return }
                self?.contextCache[primary.qid] = items
                ConceptTrail.shared.setContext(items, status: items.isEmpty ? .empty : .loaded)
                ConceptTrail.shared.noteServerResult(success: true)
            } catch {
                guard !Task.isCancelled else { return }
                self?.contextCooldown[primary.qid] = Date().addingTimeInterval(20)
                ConceptTrail.shared.setContext([], status: .unavailable)
                ConceptTrail.shared.noteServerResult(success: false)
                ConceptTagLog.log("horizon context fetch failed for \(primary.qid): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - The related-articles leg (right sidebar)

    private var relatedCache: [String: [RelatedArticle]] = [:]
    private var relatedCooldown: [String: Date] = [:]
    private var relatedTask: Task<Void, Never>?

    /// Articles near the discussion: keyed by the primary concept plus the recency window's top
    /// concepts, so the server sees the discussion, not just its headline. Same pacing rules as
    /// the context leg, same truth light.
    private func fetchRelated(for primary: ConceptTrail.Primary, recency: [String], window: String) {
        let qids = ([primary.qid] + recency.prefix(4)).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        let key = qids.joined(separator: ",")

        if let cached = relatedCache[key] {
            ConceptTrail.shared.setRelated(cached, status: cached.isEmpty ? .empty : .loaded)
            return
        }
        if let until = relatedCooldown[key], until > Date() {
            ConceptTrail.shared.setRelated([], status: .unavailable)
            return
        }
        ConceptTagLog.log("horizons: calling corpus for related articles (\(qids.count) qid(s))")

        relatedTask?.cancel()
        ConceptTrail.shared.setRelated([], status: .loading)
        ConceptTrail.shared.noteServerCall()
        relatedTask = Task { [weak self] in
            do {
                // An installed research index answers first, from the concepts and the recency
                // window. The window is the author's prose: a remote index embeds it on this
                // device and sends only the vector, never the text. Nil means no index is
                // installed, which is not a failure — fall through to the corpus route, which is
                // what works today.
                let items: [RelatedArticle]
                if let fromIndex = try await ResearchIndexProvider.relatedArticles(near: qids, window: window) {
                    items = fromIndex
                    ConceptTagLog.log("horizons: \(items.count) related from the local index")
                } else {
                    items = try await ConceptContextService().related(to: qids)
                }
                guard !Task.isCancelled else { return }
                self?.relatedCache[key] = items
                ConceptTrail.shared.setRelated(items, status: items.isEmpty ? .empty : .loaded)
                ConceptTrail.shared.noteServerResult(success: true)
            } catch {
                guard !Task.isCancelled else { return }
                self?.relatedCooldown[key] = Date().addingTimeInterval(20)
                // Two different silences, reported as two different states. With no index
                // installed and no corpus answering, there is nothing on this device that could
                // have answered — which the reader should be told, rather than being shown an
                // empty column that looks like "nothing is near your work".
                let status: ConceptTrail.ContextStatus =
                    ResearchIndexProvider.isInstalled ? .unavailable : .notInstalled
                ConceptTrail.shared.setRelated([], status: status)
                ConceptTrail.shared.noteServerResult(success: false)
                ConceptTagLog.log("horizons: related fetch failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Lattice math

    // Same shapes as BlockConceptTagging's convergence; the caches live per engine because the
    // horizons touch many more concepts than one block does.

    private var ancestryMapCache: [String: [String: Int]] = [:]
    private func ancestryCached(_ qid: String) -> [String: Int] {
        if let cached = ancestryMapCache[qid] { return cached }
        let map = store?.ancestry(of: qid) ?? [:]
        ancestryMapCache[qid] = map
        return map
    }

    private var depthValueCache: [String: Int] = [:]
    private func depthCached(_ qid: String) -> Int? {
        if let cached = depthValueCache[qid] { return cached }
        guard let depth = store?.depth(of: qid) else { return nil }
        depthValueCache[qid] = depth
        return depth
    }

    /// Shortest path between two concepts through a shared ancestor deep enough to carry
    /// meaning (depth ≥ 2). Root-level nodes connect everything to everything and are excluded —
    /// relatedness through "entity" is not relatedness.
    private func semanticDistance(_ a: String, _ b: String) -> Int? {
        let mapA = ancestryCached(a), mapB = ancestryCached(b)
        let (small, large) = mapA.count <= mapB.count ? (mapA, mapB) : (mapB, mapA)
        var best: Int?
        for (ancestor, hopsA) in small {
            guard let hopsB = large[ancestor] else { continue }
            guard (depthCached(ancestor) ?? 0) >= 2 else { continue }
            let total = hopsA + hopsB
            if best == nil || total < best! { best = total }
        }
        return best
    }

    private func deepestCommonAncestor(of cluster: [String]) -> (qid: String, depth: Int)? {
        guard var shared = cluster.first.map({ Set(ancestryCached($0).keys) }) else { return nil }
        for qid in cluster.dropFirst() {
            shared.formIntersection(ancestryCached(qid).keys)
        }
        var best: (qid: String, depth: Int)?
        for candidate in shared {
            guard let depth = depthCached(candidate) else { continue }
            if best == nil || depth > best!.depth { best = (candidate, depth) }
        }
        return best
    }

    private var chainCache: [String: [String]] = [:]
    private func hierarchyChain(for qid: String) -> [String] {
        if let cached = chainCache[qid] { return cached }
        guard let store else { return [] }
        var chain: [String] = [store.concept(qid)?.label ?? qid]
        var current = qid
        for _ in 0..<4 {
            let parents = ancestryCached(current).filter { $0.value == 1 }.keys
            let next = parents.min { a, b in
                (depthCached(a) ?? Int.max, a) < (depthCached(b) ?? Int.max, b)
            }
            guard let next, next != current else { break }
            chain.append(store.concept(next)?.label ?? next)
            current = next
        }
        let rootFirst = Array(chain.reversed())
        chainCache[qid] = rootFirst
        return rootFirst
    }
}
