//
//  ConceptContextService.swift
//  Common
//
//  The client's reach into the extraction corpus. The editor's horizons decide *what* the author
//  is discussing (on-device, always); this service asks the server what the pipeline has filed
//  under those QIDs — extracts to summarize, works to cite. See
//  `thesis/Documentation/WRITING_HORIZONS.md`.
//
//  Division of labor, restated because it is load-bearing: the server records and retrieves
//  corpus material by concept key. It is never told what the author is writing — only which
//  coordinates to look up — and nothing it returns feeds back into sense-picking.
//

import Foundation

/// One piece of corpus material filed under a concept.
public struct ConceptContextItem: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var qid: String
    public var kind: Kind
    public var title: String
    /// Pipeline-side extract or abstract. The on-device model may re-summarize for the stage;
    /// this is the raw material, kept short by the server.
    public var summary: String?
    /// Corpus of origin — "wikipedia", "arxiv", "legal", "medical", "news".
    public var source: String?
    public var url: String?
    /// Reverse citation count — how often the corpus sees this work cited by others. The
    /// importance signal for citation candidates (decided 2026-09-25).
    public var citedByCount: Int?

    public enum Kind: String, Codable, Sendable {
        case extract
        case citation
    }
}

/// Fetches corpus material for a set of concepts.
///
/// Same conventions as `SearchService`: `ServerConfig.baseURL`, bare `URLSession.shared`,
/// async/await, `URLError(.badServerResponse)` on a non-2xx. Callers are expected to treat
/// failure as "no corpus right now", not as an error worth interrupting writing for.
public struct ConceptContextService: Sendable {

    /// Own session with hard timeouts: a plain request-level `timeoutInterval` demonstrably let
    /// a failing DNS lookup dangle ~18s. Writing-time context is worthless late — fail fast,
    /// say "unavailable", let the cooldown pace the retry.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }()

    public init() {}

    /// Corpus material for `qids`, most relevant first as the server ranks it.
    ///
    /// `GET api/concepts/context?qids=Q1,Q2&limit=8`
    public func context(for qids: [String], limit: Int = 8) async throws -> [ConceptContextItem] {
        guard !qids.isEmpty else { return [] }
        guard let base = URL(string: ServerConfig.baseURL) else { throw URLError(.badURL) }

        var components = URLComponents(
            url: base.appendingPathComponent("api/concepts/context"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "qids", value: qids.joined(separator: ",")),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components?.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Writing-time context is worthless late: better a fast "unavailable" than a sidebar
        // that spins while DNS dangles (observed 11s before the default timeout noticed).
        request.timeoutInterval = 5

        let (data, response) = try await ConceptContextService.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ContextResponse.self, from: data).items
    }

    private struct ContextResponse: Codable {
        var items: [ConceptContextItem]
    }

    /// Articles like what is being written — concept-keyed retrieval from the corpus, ranked by
    /// the server. Same conventions and parser stack as `context(for:)`; different question,
    /// so a different route.
    ///
    /// `GET api/concepts/related?qids=Q1,Q2&limit=10`
    public func related(to qids: [String], limit: Int = 10) async throws -> [RelatedArticle] {
        guard !qids.isEmpty else { return [] }
        guard let base = URL(string: ServerConfig.baseURL) else { throw URLError(.badURL) }

        var components = URLComponents(
            url: base.appendingPathComponent("api/concepts/related"),
            resolvingAgainstBaseURL: false
        )
        components?.queryItems = [
            URLQueryItem(name: "qids", value: qids.joined(separator: ",")),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components?.url else { throw URLError(.badURL) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await ConceptContextService.session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(RelatedResponse.self, from: data).items
    }

    private struct RelatedResponse: Codable {
        var items: [RelatedArticle]
    }
}

/// One article the corpus considers near the author's current discussion.
public struct RelatedArticle: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var summary: String?
    /// Corpus of origin — "wikipedia", "arxiv", "legal", "medical", "news".
    public var source: String?
    public var url: String?
    /// Server-side relatedness score, higher is nearer. Opaque to the client; used for order.
    public var score: Double?
    /// The concepts that made it related — displayable as "via …".
    public var qids: [String]?
}
