import Foundation
// Core451 is no longer a package: its contents are compiled directly into both app
// targets from Common/. See COMMON_MIGRATION_PLAN.md — "there is one way".

// MARK: - Wire models for GET /api/search/local (S451 FTS5 index)

/// A single hit from the S451 full-text index.
///
/// The endpoint returns *pointers* only — an id, a title, and the separate ranking
/// factors. It does NOT return the document body, an excerpt, or tags. See the
/// TODO(content-hop) note in `search(query:...)` and in `SearchAssistantService`.
public struct LocalSearchHit: Codable, Hashable {
    public let documentID: String
    public let title: String?
    public let ftsScore: Double
    public let citationCount: Int
    /// Dead field. The server no longer ranks by reader context and returns `0` for every hit.
    /// Personalisation moved to this side — see `ConceptProfile` and `RankingWeights.profile`.
    /// Still decoded because the server still sends it.
    public let contextBoost: Double
    public let combinedScore: Double
    /// What this document is about, in the index's own keys (`wd:Q…`, `unresolved:Topic.Sub`).
    ///
    /// Absent unless the request asked for it — the field is omitted from the JSON entirely
    /// rather than sent null, hence the optional. `SearchService` asks only when it has a
    /// profile to re-rank against, since it is the one part of the response that costs
    /// anything to produce.
    public let concepts: [String]?
}

/// The envelope returned by `/api/search/local`.
public struct LocalSearchResponse: Codable {
    public let hits: [LocalSearchHit]
    public let query: String
    public let limit: Int
    public let offset: Int
    public let total: Int
    public let hasMore: Bool
}

/// A tunable ranking blend over the factors the endpoint returns unblended, plus one factor
/// the endpoint cannot compute: how well a hit matches the reader's own `ConceptProfile`.
/// Kept client-side and parameterized so the selection algorithm can be tuned against real
/// results without any server change.
///
/// Note: the factors are on different scales (fts is a relevance score, citation an integer
/// count, affinity roughly 0…n), so weights are empirical, not probabilities — tune them once
/// you can see live hits. That caveat applies hardest to `profile`, which has never been
/// tuned against anything: it is set high enough to visibly participate and no higher.
public struct RankingWeights: Sendable {
    public var fts: Double
    public var citation: Double
    /// Weight on the server's `contextBoost`, which is now always 0. Retained so the blend
    /// still maps 1:1 onto the wire fields; it cannot affect the ordering.
    public var context: Double
    /// Weight on `ConceptProfile.affinity(for:)`. Inert unless a profile is supplied.
    public var profile: Double

    public init(fts: Double, citation: Double, context: Double, profile: Double = 0) {
        self.fts = fts
        self.citation = citation
        self.context = context
        self.profile = profile
    }

    /// v1 default — "probably most cited": citation-dominant with a light relevance tiebreak,
    /// and a profile term that does nothing until a caller passes a profile.
    public static let `default` = RankingWeights(fts: 0.1, citation: 1.0, context: 0.0, profile: 5.0)

    func score(_ hit: LocalSearchHit, against readerProfile: ConceptProfile?) -> Double {
        // `ftsScore` is SQLite FTS5 `bm25()`, which is negative-and-lower-is-better: the server
        // returns hits in *ascending* ftsScore order, so -4.0988 is a better match than -4.0526.
        // Every other term here is higher-is-better and we sort descending, so the sign is
        // flipped once, here, rather than asking each caller to hold a negative weight.
        //
        // This was previously `fts * hit.ftsScore`, which inverted relevance — with a corpus
        // whose citationCount is 0 the fts term is the only live one, so the blend was reliably
        // surfacing the *least* relevant document in the over-fetched pool.
        var total = fts * -hit.ftsScore
            + citation * Double(hit.citationCount)
            + context * hit.contextBoost
        if let readerProfile, let concepts = hit.concepts {
            total += profile * readerProfile.affinity(for: concepts)
        }
        return total
    }
}

/// Real full-text search against the S451 server's FTS5 index.
///
/// Replaces the `FakeSearchResults` mock path. Reuses `ServerConfig.baseURL` and `URLSession`,
/// the same substrate `MilestoneService`/`EscrowService`/`PersonaResolver` already use.
public struct SearchService {
    public init() {}

    /// Query the FTS5 index and map hits onto the app's `SearchResult` model.
    ///
    /// TODO(content-hop): `/api/search/local` returns no document body, so the resulting
    /// `SearchSnippet.snippet` and `.tags` are empty. Any consumer that needs to reason over
    /// document *content* (e.g. inferring template variables for the "make me a will" flow)
    /// must fetch each top hit's body — via a get-document endpoint or `documentUrl` (S3) —
    /// before handing text to FoundationModels. Titles alone are not enough.
    /// Passing a `profile` is what turns on personalisation, and it does so entirely locally:
    /// the profile is never sent, never hashed into the request, and never named in it. The
    /// request is still just `q` and `limit`. All it changes on the wire is that we ask the
    /// server to say what each hit is *about*, and we decide what that is worth here.
    public func search(query: String,
                       limit: Int = 20,
                       weights: RankingWeights = .default,
                       profile: ConceptProfile? = nil) async throws -> SearchResult {
        // We re-rank client-side, so pull a wider pool than we return — otherwise the blend
        // only reorders the server's top `limit` by combinedScore. The floor of 50 is not
        // enough on its own: at `limit: 50` it would return exactly the pool it was given and
        // the re-rank would have no headroom, so the pool scales with the request too.
        // See TICKET below.
        let response = try await fetch(query: query,
                                       limit: max(limit * 3, 50),
                                       withConcepts: profile != nil)

        let ranked = response.hits
            .map { (hit: $0, score: weights.score($0, against: profile)) }
            .sorted { $0.score > $1.score }
            .map(\.hit)
        let hits = Array(ranked.prefix(limit))

        let resultID = UUID()
        let snippets = hits.enumerated().map { index, hit in
            SearchSnippet(
                resultID: resultID,
                index: index,
                title: hit.title ?? hit.documentID,
                tags: [],                 // TODO(content-hop): not returned by search
                url: hit.documentID,      // TODO: resolve documentID → canonical URL/DID
                snippet: ""               // TODO(content-hop): body not returned by search
            )
        }
        return SearchResult(id: resultID, query: query, snippets: snippets)
    }

    // MARK: - Networking

    private func fetch(query: String,
                       limit: Int,
                       withConcepts: Bool) async throws -> LocalSearchResponse {
        guard let base = URL(string: ServerConfig.baseURL) else { throw URLError(.badURL) }
        guard var components = URLComponents(
            url: base.appendingPathComponent("api/search/local"),
            resolvingAgainstBaseURL: false
        ) else { throw URLError(.badURL) }
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        if withConcepts {
            items.append(URLQueryItem(name: "withConcepts", value: "1"))
        }
        components.queryItems = items
        guard let url = components.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LocalSearchResponse.self, from: data)
    }
}

// TICKET (server, S451): return ranking factors for the full match set, so ranking is a true
// global ordering instead of a re-rank over an over-fetched pool. Cheap — ftsScore and
// citationCount are already computed per hit. Note the second half of the original ticket
// ("or accept the blend weights server-side") is now deliberately off the table: sending the
// weights would mean sending the reader's profile, which is the thing this design keeps here.
// The over-fetched pool is the price of that, and the tail beyond it is the known cost.
// TICKET (server, S451): include `excerpt` (already on IndexedDocument, ≤500 chars) per hit so
// snippet display works without a second round-trip. Full body still needs the content-hop.
