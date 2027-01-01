//
//  RemoteResearchIndex.swift
//  Common
//
//  The research index over the network: Server451's `451serve`, searched by vector.
//
//  ── The draft stays on the device ──────────────────────────────────────────────────────────
//
//  The margin column's query is the author's unfinished writing — the recency window, on every
//  typing pause. So this index never sends text. A `.sentence` is embedded here, on this device,
//  by a `QueryEmbedding` (bge-small on the Neural Engine, the model every corpus was built with),
//  and only the vector and the concept ids the device already resolved go out, in a POST body
//  (`POST /v1/corpora/{c}/search`), which the server neither logs nor echoes. Without an embedder
//  a sentence is refused rather than sent as text: "a remote index handed `.sentence` receives the
//  user's draft prose" (`QueryPayload`), and this one will not take that choice for the author.
//
//  A vector is not zero-leak — embeddings are partly invertible — which is why
//  `IndexCapabilities.isRemote` is true here and a face may say so.
//
//  ── What the server does not do yet, said rather than faked ────────────────────────────────
//
//  - Entities travel with every query and the server reports `used: false`: no entity signal in
//    its ranking yet. So `entityOverlap.shared` is empty on every result, and an entity-only query
//    (no text, only QIDs — what `ResearchIndexProvider.relatedArticles` asked before it had a
//    window to send) is refused with `.unavailable`, not answered with vector-less guesses.
//  - No paragraph tier, so a paragraph request is reported in `tiersRequestedButMissing`.
//  - `rank` is the best cosine similarity (the int8 dot product). Within one corpus the results
//    keep the server's own order (authority re-rank, commentary demoted), which it doesn't report
//    as a number; several corpora are merged on similarity, the one number they share.
//

import Foundation

/// Text in, unit vector out, on this device. Stamped, so a server can refuse a vector from a
/// model its collections weren't built with.
public protocol QueryEmbedding: Sendable {
    var model: String { get }
    var pooling: String { get }
    var dimension: Int { get }
    func embed(_ text: String) async throws -> [Float]
}

extension QueryEmbedding {
    public func queryVector(_ text: String) async throws -> QueryVector {
        QueryVector(values: try await embed(text), model: model, dimension: dimension, pooling: pooling)
    }
}

public actor RemoteResearchIndex: ResearchIndex {

    /// What every collection 451serve serves was built with; the server refuses anything else.
    public static let model = "BAAI/bge-small-en-v1.5"
    public static let pooling = "cls+l2"
    public static let dimension = 384

    /// Server corpus names that differ from the client's `Corpus` names.
    static let serverNames: [Corpus: String] = [.wikipedia: "wiki-summary", .caselaw: "courtlistener"]
    static func corpus(server name: String) -> Corpus {
        serverNames.first { $0.value == name }?.key ?? Corpus(name)
    }
    static func serverName(_ c: Corpus) -> String { serverNames[c] ?? c.rawValue }

    /// Server tier directories as the contract's tiers. CourtListener's `case` tier embeds each
    /// opinion's opening, one row per case: the recall tier there, so `.abstract`.
    static func tier(server name: String) -> IndexTier? {
        switch name {
        case "claim": return .claim
        case "abstract", "case": return .abstract
        default: return nil
        }
    }

    public nonisolated let base: URL
    let embedder: (any QueryEmbedding)?
    let session: URLSession
    let timeout: TimeInterval
    /// Read once, like a local index's capabilities; `refresh()` drops it.
    private var served: Served?

    struct Served {
        struct Entry { let name: String; let tiers: [IndexTier: (name: String, vectors: Int)]; let citations: Bool }
        let corpora: [Corpus: Entry]
    }

    public init(base: URL, embedder: (any QueryEmbedding)?, session: URLSession = .shared, timeout: TimeInterval = 15) {
        self.base = base
        self.embedder = embedder
        self.session = session
        self.timeout = timeout
    }

    public func refresh() { served = nil }

    // MARK: - ResearchIndex

    public func capabilities() async throws -> IndexCapabilities {
        let s = try await corpora()
        var collections: [Corpus: [IndexTier: CollectionStamp]] = [:]
        for (corpus, entry) in s.corpora {
            for (tier, t) in entry.tiers {
                collections[corpus, default: [:]][tier] = CollectionStamp(
                    embeddingModel: Self.model, dimension: Self.dimension, quantization: "int8",
                    pooling: Self.pooling, int8Scale: 127, vectorCount: t.vectors)
            }
        }
        return IndexCapabilities(
            collections: collections,
            // Surfaces are resolved on this device against its own pack; only QIDs go out.
            surfaceNormalisation: SQLiteConceptStore.supportedNormalisation,
            citationIndexAvailable: s.corpora.values.contains { $0.citations },
            isRemote: true)
    }

    public func search(_ query: IndexQuery) async throws -> IndexResponse {
        let vector = try await vector(for: query.payload, hasEntities: !query.entities.isEmpty)
        let s = try await corpora()
        let wanted = query.corpora.isEmpty ? Set(s.corpora.keys) : query.corpora.intersection(s.corpora.keys)

        var jobs: [(corpus: Corpus, entry: Served.Entry, tier: IndexTier, serverTier: String)] = []
        var searchedTiers = Set<IndexTier>()
        for corpus in wanted.sorted(by: { $0.rawValue < $1.rawValue }) {
            let entry = s.corpora[corpus]!
            for tier in query.tiers {
                guard let t = entry.tiers[tier] else { continue }
                jobs.append((corpus, entry, tier, t.name))
                searchedTiers.insert(tier)
            }
        }
        let limit = max(1, min(query.limit, 100))
        let body = Body(vector: vector, entities: query.entities.map(\.qid))

        let answers = try await withThrowingTaskGroup(of: (Corpus, IndexTier, [ServerResult]).self) { group in
            for job in jobs {
                group.addTask {
                    let r = try await self.post(corpus: job.entry.name, tier: job.serverTier, limit: limit, body: body)
                    return (job.corpus, job.tier, r)
                }
            }
            var out: [(Corpus, IndexTier, [ServerResult])] = []
            for try await a in group { out.append(a) }
            return out
        }

        // One result per document: claim and abstract can both find a paper.
        var merged: [String: (corpus: Corpus, first: ServerResult, matches: [IndexTier: TierMatch], order: Int)] = [:]
        for (corpus, tier, results) in answers {
            for (i, r) in results.enumerated() {
                let match = TierMatch.cosine(r.similarity)
                if var m = merged[r.documentId] {
                    if (m.matches[tier]?.similarity ?? -1) < match.similarity { m.matches[tier] = match }
                    if r.claim != nil && m.first.claim == nil { m.first = r }
                    m.order = min(m.order, i)
                    merged[r.documentId] = m
                } else {
                    merged[r.documentId] = (corpus, r, [tier: match], i)
                }
            }
        }
        // One corpus: the server's order (its authority re-rank and commentary demotion), so a
        // result may sit above one with a higher `rank`. Several: sorted on similarity.
        let single = Set(merged.values.map(\.corpus)).count <= 1
        let results = merged.values.sorted { a, b in
            if single, a.order != b.order { return a.order < b.order }
            let x = a.matches.values.map(\.rawValue).max() ?? 0, y = b.matches.values.map(\.rawValue).max() ?? 0
            return x != y ? x > y : a.first.documentId < b.first.documentId
        }
        .prefix(limit)
        .map { m in
            IndexResult(
                id: ResultID(did: m.first.documentId, corpus: m.corpus, native: m.first.externalId),
                matchedTiers: Set(m.matches.keys),
                title: m.first.title ?? m.first.externalId ?? m.first.documentId,
                claim: m.first.claim.map { ClaimSpan(text: $0) },
                evaluation: Evaluation(tierMatches: m.matches, entityOverlap: EntityOverlap(shared: []),
                                       rank: m.matches.values.map(\.rawValue).max() ?? 0))
        }

        let movement = query.previousVector.map { prev -> TopicMovement in
            let dot = zip(prev.values, vector.values).reduce(Float(0)) { $0 + $1.0 * $1.1 }
            return TopicMovement(distance: Double(1 - dot))
        }
        return IndexResponse(
            results: Array(results), topicMovement: movement,
            coverage: Coverage(
                corporaSearched: Set(jobs.map(\.corpus)), tiersSearched: searchedTiers,
                tiersRequestedButMissing: query.tiers.subtracting(searchedTiers),
                citationIndexAvailable: jobs.contains { $0.entry.citations }))
    }

    public func citers(of id: ResultID, limit: Int) async throws -> [CitationRef] {
        var c = URLComponents(url: url("v1/corpora", Self.serverName(id.corpus), "documents", id.did, "cited-by"),
                              resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "limit", value: String(max(1, min(limit, 500))))]
        var req = URLRequest(url: c.url!, timeoutInterval: timeout)
        req.httpMethod = "GET"
        let out: CitationOutput = try await send(req)
        return out.results.map {
            CitationRef(id: ResultID(did: $0.documentId, corpus: id.corpus, native: $0.externalId),
                        title: $0.title ?? $0.externalId ?? $0.documentId)
        }
    }

    // MARK: - The query vector

    func vector(for payload: QueryPayload, hasEntities: Bool) async throws -> QueryVector {
        let v: QueryVector
        switch payload {
        case .vector(let given):
            v = given
        case .sentence(let text):
            let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw IndexError.unavailable(hasEntities
                    ? "the server can't search by concepts alone yet; send the text around them (embedded on this device)"
                    : "nothing to search for")
            }
            guard let embedder else {
                throw IndexError.unavailable("no on-device embedding model, and the draft isn't sent as text")
            }
            v = try await embedder.queryVector(text)
        }
        guard v.model == Self.model, v.pooling == Self.pooling, v.dimension == Self.dimension,
              v.values.count == Self.dimension else {
            throw IndexError.incompatible(expected: "\(Self.model) \(Self.pooling) \(Self.dimension)",
                                          found: "\(v.model) \(v.pooling) \(v.values.count)")
        }
        return v
    }

    // MARK: - Wire

    struct Body: Encodable {
        struct Vector: Encodable { let values: [Float]; let model: String; let dimension: Int; let pooling: String }
        let vector: Vector
        let entities: [String]
        var tier: String?
        var limit: Int?
        init(vector v: QueryVector, entities: [String]) {
            vector = Vector(values: v.values, model: v.model, dimension: v.dimension, pooling: v.pooling)
            // The server takes at most 64; the margin sends five.
            self.entities = Array(entities.prefix(64))
        }
    }

    struct ServerResult: Decodable {
        let rank: Int
        let similarity: Double
        let documentId: String
        let externalId: String?
        let title: String?
        let claim: String?
    }
    struct ServerResponse: Decodable { let results: [ServerResult] }

    struct CorporaResponse: Decodable {
        struct Tier: Decodable { let name: String; let vectors: Int }
        struct Entry: Decodable { let name: String; let tiers: [Tier]; let citations: Bool }
        let corpora: [Entry]
    }

    struct CitationOutput: Decodable {
        struct Case: Decodable { let documentId: String; let externalId: String?; let title: String? }
        let results: [Case]
    }

    struct ServerError: Decodable { let reason: String? }

    func corpora() async throws -> Served {
        if let served { return served }
        var req = URLRequest(url: url("v1/corpora"), timeoutInterval: timeout)
        req.httpMethod = "GET"
        let r: CorporaResponse = try await send(req)
        var out: [Corpus: Served.Entry] = [:]
        for c in r.corpora {
            var tiers: [IndexTier: (String, Int)] = [:]
            for t in c.tiers {
                guard let tier = Self.tier(server: t.name), tiers[tier] == nil else { continue }
                tiers[tier] = (t.name, t.vectors)
            }
            out[Self.corpus(server: c.name)] = Served.Entry(name: c.name, tiers: tiers.mapValues { (name: $0.0, vectors: $0.1) },
                                                             citations: c.citations)
        }
        let s = Served(corpora: out)
        served = s
        return s
    }

    func post(corpus: String, tier: String, limit: Int, body: Body) async throws -> [ServerResult] {
        var b = body
        b.tier = tier
        b.limit = limit
        var req = URLRequest(url: url("v1/corpora", corpus, "search"), timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(b)
        let r: ServerResponse = try await send(req)
        return r.results
    }

    nonisolated func url(_ parts: String...) -> URL {
        parts.reduce(base) { $0.appendingPathComponent($1) }
    }

    func send<T: Decodable>(_ req: URLRequest) async throws -> T {
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: req) } catch let e as URLError {
            // Offline, timed out, refused: one state for a face to render, not Foundation's.
            throw IndexError.unavailable("\(base.host ?? base.absoluteString) didn't answer: \(e.localizedDescription)")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let reason = (try? JSONDecoder().decode(ServerError.self, from: data))?.reason ?? ""
            throw IndexError.unavailable("\(base.host ?? base.absoluteString) answered \(status)\(reason.isEmpty ? "" : ": \(reason)")")
        }
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw IndexError.unavailable("\(base.host ?? base.absoluteString) answered in an unexpected shape")
        }
    }
}
