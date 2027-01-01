//
//  ResearchIndexProvider.swift
//  Common
//
//  Where the app finds a `ResearchIndex`, and what the margin column shows when there is not one.
//
//  Nothing registers an index yet — the search package and its artifacts are being built
//  elsewhere. That is the point of this file: the absence has to be a *named, rendered* state
//  rather than an empty list, because an empty list is indistinguishable from "nothing matched"
//  and the two mean opposite things to someone writing.
//
//  The precedent is already in this codebase and worth following exactly:
//  `SQLiteConceptStore.resolved()` returns nil and `BlockConceptTagging` logs "TAGGING OFF — no
//  concept pack installed". Not an error, not a silent no-op — a state the app admits to. The
//  research index gets the same treatment.
//
//  ── Why an adapter to `RelatedArticle` lives here ──────────────────────────────────────────
//
//  The right sidebar already renders `[RelatedArticle]` from `ConceptContextService`, and that
//  path works today against `api/concepts/related`. Replacing it outright would trade a working
//  flow for an unbuilt one. So the index, when it arrives, feeds the *same* panel through
//  `relatedArticles(near:)`, and the server path stays as the fallback until the index can beat
//  it. The two produce the same type and the panel does not know which answered.
//
//  Note what the adapter does with `claim`: it becomes the row's summary. That is the concrete
//  version of the claim-tier argument — the contribution sentence is the display line, and no
//  on-device model has to run to produce it.
//

import Foundation

/// The app's current research index, if one is installed.
///
/// Deliberately a plain registry rather than an environment value or a singleton that constructs
/// something: there is no default index, and inventing one that returns empty results would
/// recreate the exact ambiguity this file exists to remove.
public enum ResearchIndexProvider {

    private static let lock = NSLock()
    private static var index: (any ResearchIndex)?

    /// The installed index, or nil when none is. Nil is a supported configuration.
    public static var current: (any ResearchIndex)? {
        lock.lock()
        defer { lock.unlock() }
        return index
    }

    /// True when a face should say "no research index installed" rather than "nothing found".
    public static var isInstalled: Bool { current != nil }

    /// Registers the index for the rest of the process. Called once at launch by whatever owns
    /// the downloaded artifacts.
    public static func register(_ newIndex: any ResearchIndex) {
        lock.lock()
        index = newIndex
        lock.unlock()
    }

    /// Drops the registered index. Exists for tests and for an uninstall path.
    public static func clear() {
        lock.lock()
        index = nil
        lock.unlock()
    }

    // MARK: - The sidebar's question, asked of the index

    /// Articles near a set of concepts and the text around them, shaped for the existing
    /// right-sidebar panel.
    ///
    /// `window` is the recency window — the author's last paragraphs. It is handed to the index as
    /// `.sentence`, and what happens to it is the index's to say: a local index embeds it in
    /// process; `RemoteResearchIndex` embeds it on this device and sends only the vector, and
    /// refuses rather than send the text when it has no embedder. Without a window the query is
    /// entity-only, which an index may not serve yet (the remote one doesn't, and says so).
    ///
    /// Returns nil when no index is installed, which the caller must render differently from an
    /// empty array. An empty array means the index was asked and had nothing.
    public static func relatedArticles(
        near qids: [String],
        window: String? = nil,
        limit: Int = 10
    ) async throws -> [RelatedArticle]? {
        guard let index = current else { return nil }
        let text = window?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !qids.isEmpty || !text.isEmpty else { return [] }

        let query = IndexQuery(
            payload: .sentence(text),
            entities: qids.map { EntityID(qid: $0) },
            tiers: [.claim],
            limit: limit
        )

        let response = try await index.search(query)
        return response.results.map(RelatedArticle.init(indexResult:))
    }
}

extension RelatedArticle {

    /// Maps a contract result onto the row type the sidebar already draws.
    ///
    /// `summary` takes the claim span when there is one. A contribution sentence is a better
    /// sidebar line than a truncated abstract and costs nothing to produce, which is the whole
    /// case for the claim tier stated in one assignment.
    init(indexResult result: IndexResult) {
        self.init(
            // The DID, because it is the only identifier every document has — 5,988 Wikipedia
            // articles carry no native id at all. A row keyed on an interpolated Optional would
            // read "arxiv/nil" and, worse, collide for every such article.
            id: result.id.did,
            title: result.title,
            summary: result.claim?.text,
            source: result.id.corpus.rawValue,
            url: result.url?.absoluteString,
            // The fused rank, not the raw vector distance: the panel orders by what the index
            // actually ranked by. Negated nowhere — higher is nearer, matching this field's
            // documented meaning.
            score: result.evaluation.rank,
            // The overlap, not every entity the paper carries. This field is documented as "the
            // concepts that made it related — displayable as 'via …'", and a paper's full entity
            // list would render a "via" line naming things the author never wrote about.
            qids: result.evaluation.entityOverlap.shared.map(\.qid)
        )
    }
}
