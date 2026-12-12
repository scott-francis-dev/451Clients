//
//  ResearchIndexAPI.swift
//  Common
//
//  The 451 research index — query contract, v1.
//
//  Authored from the client side on 2026-12-11, which is deliberate: it is the consumer that
//  fixes the contract, and the only place you can tell whether this API is right is in front of
//  someone typing a sentence. Revised the same day against measurements from the extraction
//  pipeline; the places where a measurement overturned a guess are marked.
//
//  This is the "one small, stable query API" that Thesis, the demo CLI, MCP and the home server
//  all speak. Nothing here depends on SQLite, on an ANN library, or on a transport, so the same
//  types serve a local index and a remote one. "Local vs remote is a setting" only holds if the
//  setting cannot be observed through the API, which is the governing constraint below.
//
//  ── The one rule ───────────────────────────────────────────────────────────────────────────
//
//  Return ranked results with the evaluation attached PER RESULT. Never a pre-composed blob.
//
//  Three faces take three different cuts of the same response:
//
//      chat / demo CLI   summary → ~10 results → reverse citations      (human, asking)
//      margin column     2–3 results, citation count as a number        (human, writing)
//      MCP               structured results, no summary at all          (agent)
//
//  Chat and margin disagree about ORDER — in chat the summary comes first because a question was
//  asked; while drafting, a summary arriving first is an interruption. So composition belongs to
//  the caller and this API must not do it.
//
//  ── What is deliberately absent ────────────────────────────────────────────────────────────
//
//  Summarisation. The on-device note is `ResultAnnotator`, a separate protocol, because an agent
//  does not want it — an agent IS the summariser — and because it runs on a different schedule:
//  after a typing pause, over at most three results, cached by `ResultID`. Folding it into
//  `search` would make every MCP call pay for prose nobody reads.
//
//  ── Nil means "not measured" ───────────────────────────────────────────────────────────────
//
//  Throughout: an optional that is nil says the signal was not computed, never that it was
//  computed as zero. The distinction is the whole reason several fields here are optional, and
//  it has already been defeated once in this system — see `CitationSignal`.
//

import Foundation

// MARK: - Identity

/// Which corpus a result came from. Downloads are per-corpus, so this is also the unit of
/// "installed".
///
/// A string wrapper rather than a closed enum, and that is a versioning decision. The brief has
/// news arriving later, and universities running their own pipelines — with a `Codable` enum, one
/// unknown corpus string makes an old client fail to decode the *entire* response instead of
/// skipping one result. A wrapper degrades; an enum breaks.
public struct Corpus: RawRepresentable, Codable, Hashable, Sendable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    public static let arxiv = Corpus("arxiv")
    public static let wikipedia = Corpus("wikipedia")
    public static let pubmed = Corpus("pubmed")
    public static let caselaw = Corpus("caselaw")
}

/// A result's address.
///
/// **`did` is the identity; `native` is a courtesy.** That is the reverse of this type's first
/// draft, and a measurement settled it: 5,988 of 7,113,590 built Wikipedia documents carry no
/// Wikidata QID, and the projector keys those on title rather than dropping them. A title is not
/// stable across a rename, so a required native id would have to be either a lie or absent — and
/// the type could express neither.
///
/// Every document in the corpus has a `did:451:<uuid>`: derived, present without exception,
/// stable across rebuilds, and the corpus's own primary key. So that is the address.
///
/// `native` stays because it is what a reader recognises — "arXiv:2601.00002" means something to
/// a person and a UUID does not — and because it is what an outbound link is built from. It is
/// display and provenance, never identity.
public struct ResultID: Codable, Hashable, Sendable {
    /// `did:451:<uuid>`. The identity.
    public let did: String
    public let corpus: Corpus
    /// The corpus's own id where one exists — an arXiv id, a PMID, a docket number — kept
    /// verbatim rather than renumbered. Nil for a document the corpus could only key on title.
    public let native: String?

    public init(did: String, corpus: Corpus, native: String? = nil) {
        self.did = did
        self.corpus = corpus
        self.native = native
    }

    /// Identity is the DID alone. Synthesised conformance would fold `native` in, and then the
    /// same document fetched twice — once with its arXiv id resolved, once without — would be two
    /// different results to `Set`, to a dictionary, and to SwiftUI's `ForEach`.
    public static func == (lhs: ResultID, rhs: ResultID) -> Bool { lhs.did == rhs.did }
    public func hash(into hasher: inout Hasher) { hasher.combine(did) }
}

/// A Wikidata Q-number. The join layer across every corpus.
public struct EntityID: Codable, Hashable, Sendable, CustomStringConvertible {
    public let qid: String
    public init(qid: String) { self.qid = qid }
    public var description: String { qid }
}

/// Which vector collection a match came from. Not cosmetic: a claim match and an abstract match
/// mean different things to a reader, and the margin column may want only the first.
public enum IndexTier: String, Codable, Sendable, CaseIterable {
    /// The paper's contribution sentences — "who claims something near where I am going".
    case claim
    /// The whole abstract — "what exists in this area at all". Recall, and the backstop for
    /// papers whose claim extraction failed.
    ///
    /// **Settled by measurement on 2026-12-11, after a false alarm worth recording.** The
    /// pipeline briefly embedded a 400-character excerpt taken from the front, which would have
    /// made this a *background* tier: 93.9% of arXiv abstracts exceed 400 characters (mean 1,028,
    /// median 1,014), so the result and conclusion were being cut off. The fix was not a better
    /// excerpt rule but no excerpt at all — abstracts average ~257 tokens and only 0.01% exceed
    /// bge-small's 512-token window, so the whole abstract is embedded and no structural
    /// assumption about where the contribution sits is baked into the vectors. `excerpt` survives
    /// in the pipeline as a *display* field only.
    ///
    /// Consequence for the claim tier: it is a **precision gain over a correct abstract vector**,
    /// not a rescue from a broken one. A three-way retrieval comparison — head-400, tail-400, full
    /// abstract over January 2026's papers — is the baseline a claim tier must beat, and it is
    /// worth having that number before treating the claim tier as settled.
    case abstract
    /// Paragraph-level full text. The only tier that can give a pinpoint passage.
    case paragraph
}

/// What one installed vector collection was built with.
///
/// Per collection rather than per index, because corpora are installed independently and built at
/// different times: a device can legitimately hold Wikipedia quantised to binary and arXiv to
/// int8, from builds weeks apart. A single global stamp would assert something the packaging
/// model does not guarantee.
public struct CollectionStamp: Codable, Hashable, Sendable {
    /// e.g. "BAAI/bge-small-en-v1.5".
    public let embeddingModel: String
    /// e.g. 384.
    public let dimension: Int
    /// "binary" | "int8" | "float32".
    public let quantization: String
    /// How vectors were pooled and normalised — e.g. "cls+l2". Carried because two builds of the
    /// same model with different pooling are not comparable. Not hypothetical: bge-small-en-v1.5
    /// pools on CLS and gte-small pools on the token mean, and both are 384-dimensional, so
    /// dimension agreement proves nothing on its own.
    public let pooling: String
    /// The divisor an int8 collection was quantised with — 127.0 in the current build. Nil for
    /// any other quantisation.
    public let int8Scale: Double?
    /// Which end of each byte the first component sits in, for a binary collection. Nil for any
    /// other quantisation.
    ///
    /// Carried because getting it wrong is **undetectable by smoke test**: Hamming distances over
    /// reversed-order 384-bit vectors still land in the plausible 150–230 band, so the index
    /// looks like it works and fails every retrieval.
    public let bitOrder: BitOrder?
    public let vectorCount: Int
    public let builtAt: Date?

    public enum BitOrder: String, Codable, Sendable {
        case msbFirst
        case lsbFirst
    }

    public init(
        embeddingModel: String,
        dimension: Int,
        quantization: String,
        pooling: String,
        int8Scale: Double? = nil,
        bitOrder: BitOrder? = nil,
        vectorCount: Int,
        builtAt: Date? = nil
    ) {
        self.embeddingModel = embeddingModel
        self.dimension = dimension
        self.quantization = quantization
        self.pooling = pooling
        self.int8Scale = int8Scale
        self.bitOrder = bitOrder
        self.vectorCount = vectorCount
        self.builtAt = builtAt
    }

    /// Whether a query vector can be compared against this collection at all. A mismatch is not
    /// a worse query, it is a meaningless one: every distance comes back plausible and wrong.
    ///
    /// Pooling is compared, not just model and dimension. The stamp documented pooling as fatal
    /// and then this method ignored it, which made the field decorative — the exact shape of bug
    /// the stamp exists to catch.
    public func accepts(_ vector: QueryVector) -> Bool {
        vector.model == embeddingModel
            && vector.dimension == dimension
            && vector.pooling == pooling
    }
}

// MARK: - The query

/// What the caller is matching against.
///
/// Two cases rather than one, and the difference is a privacy decision rather than an
/// optimisation. A local index should be handed `.sentence` and embed it in-process. A remote
/// index handed `.sentence` receives the user's draft prose; handed `.vector` it receives
/// something far less legible. Neither is zero-leak — embeddings are partially invertible — so
/// the choice belongs to the caller and must be visible in the type.
public enum QueryPayload: Codable, Sendable {
    case sentence(String)
    case vector(QueryVector)
}

/// A query embedding, with the stamp needed to reject it at the boundary. Same disease and same
/// cure as a concept pack carrying the wrong `surface_normalisation`.
public struct QueryVector: Codable, Sendable {
    public let values: [Float]
    public let model: String
    public let dimension: Int
    /// Must match the collection's `pooling`. Two 384-dimensional models from the same shortlist
    /// — bge-small on CLS, gte-small on the token mean — are interchangeable to every check that
    /// compares only model name and dimension, and produce silently incomparable vectors.
    public let pooling: String

    public init(values: [Float], model: String, dimension: Int, pooling: String) {
        self.values = values
        self.model = model
        self.dimension = dimension
        self.pooling = pooling
    }
}

/// One sentence's worth of question.
public struct IndexQuery: Codable, Sendable {
    public var payload: QueryPayload

    /// Entities the caller already resolved locally from the Wikidata pack. Passed in rather than
    /// re-derived: the client has the pack open on the keystroke path and the lookup is
    /// microseconds, so making the index redo it would move work across a transport for nothing.
    /// Empty is legal and simply removes the entity signal.
    public var entities: [EntityID]

    /// The previous sentence's vector, when the caller wants `topicMovement` back. Nil on the
    /// first sentence, and nil whenever the caller does not care.
    public var previousVector: QueryVector?

    /// Which tiers to search. The margin column asks for `[.claim]` and gets a cheap, sharp
    /// answer; a chat asks for everything. Tiers that are not installed are reported through
    /// `IndexResponse.coverage` rather than failing the query.
    public var tiers: Set<IndexTier>

    /// Which corpora to search. Empty means every installed corpus.
    public var corpora: Set<Corpus>

    /// How many results to return. This is a RANKING depth, not a summarisation depth — 20 here
    /// and 3 through the annotator is the intended shape.
    public var limit: Int

    public init(
        payload: QueryPayload,
        entities: [EntityID] = [],
        previousVector: QueryVector? = nil,
        tiers: Set<IndexTier> = [.claim, .abstract],
        corpora: Set<Corpus> = [],
        limit: Int = 20
    ) {
        self.payload = payload
        self.entities = entities
        self.previousVector = previousVector
        self.tiers = tiers
        self.corpora = corpora
        self.limit = limit
    }
}

// MARK: - The result

/// A paper's contribution, as stored at index time.
///
/// **Copied text, not offsets into the source** — and that is the reverse of what this file first
/// proposed. The measurement that settled it: 21.9% of harvested arXiv abstracts contain undecoded
/// HTML entities (`&#39;`, `&#34;`) that the build-time normaliser decodes, and abstracts arrive
/// hard-wrapped with newlines the normaliser unwraps. Decoding one `&#39;` shifts every later
/// offset by four. So an offset into "the abstract" is an offset into a text that does not exist
/// anywhere the client can fetch, and is therefore not checkable — which was the whole argument
/// for offsets. A copy costs ~200 bytes against a vector tier measured in hundreds of megabytes.
///
/// `normalisedRange` is kept for the one case where it is meaningful: offsets into the *normalised*
/// abstract, as **UTF-8 byte offsets**, usable only by a caller holding that same normalised text.
/// The unit is stated because it is not inferable, and because `"\r\n"` being a single Swift
/// `Character` has already produced several defects in this system.
public struct ClaimSpan: Codable, Sendable {
    public let text: String
    /// UTF-8 byte offsets into the normalised abstract — not the abstract as fetched from source.
    public let normalisedRange: Range<Int>?
    /// Which normaliser produced the text those offsets index into.
    public let normaliser: String?

    public init(text: String, normalisedRange: Range<Int>? = nil, normaliser: String? = nil) {
        self.text = text
        self.normalisedRange = normalisedRange
        self.normaliser = normaliser
    }
}

/// A located passage. Only the paragraph tier can produce one.
public struct Passage: Codable, Sendable {
    public let text: String
    public let paragraphIndex: Int
    public let page: Int?

    public init(text: String, paragraphIndex: Int, page: Int? = nil) {
        self.text = text
        self.paragraphIndex = paragraphIndex
        self.page = page
    }
}

/// How the entity signal landed. Reported rather than folded into the score, because "these two
/// mention the same three things" is a fact a reader can act on and a number is not.
public struct EntityOverlap: Codable, Sendable {
    public let shared: [EntityID]
    /// Lowest-common-ancestor distance to the nearest established thread, when computable. Nil
    /// when the concept closure is absent, which it currently is on the client — the pack carries
    /// `parents` only. Nil means "not measured", never "zero divergence".
    public let divergence: Double?

    public init(shared: [EntityID], divergence: Double? = nil) {
        self.shared = shared
        self.divergence = divergence
    }
}

/// The citation signal.
///
/// Optional at the type level, and the reason is specific: the citation index is a later
/// deliverable, so `nil` means NOT AVAILABLE and must render as "citation index not installed" —
/// distinct from an available index reporting zero, which means nobody cited this.
///
/// **That distinction has already been defeated once, so do not determine availability by
/// schema introspection.** The pipeline creates `citation_edges` and its reverse index
/// unconditionally, and the first corpus build populated it with zero rows. A client probing
/// "does the table exist" gets `true` and renders "0 citations" for every result in the corpus.
/// Availability must come from a row count or an explicit meta flag.
public struct CitationSignal: Codable, Sendable {
    public let citedByCount: Int
    /// Whether this count puts the result in the top decile for its corpus and year — the cheap
    /// half of the citation feature, enough to colour a row without reranking anything.
    public let highlyCited: Bool

    public init(citedByCount: Int, highlyCited: Bool) {
        self.citedByCount = citedByCount
        self.highlyCited = highlyCited
    }
}

/// How near one tier's vector came, in a form that can actually be compared.
///
/// This replaces a bare `[IndexTier: Double]` named "distance", and the reason is a defect rather
/// than a preference. The two quantisations in this system measure with opposite polarity on
/// incommensurate scales:
///
///     binary   Hamming over 384 sign bits    0…384, integer    LOWER is nearer
///     int8     dot product, L2-normalised    −1…1              HIGHER is nearer
///
/// One `Double` cannot hold both, and the convenience accessor over it took `min()` — so given a
/// Hamming of 42 and a cosine of 0.91 it returned 0.91 and called it the nearest. Worse, the
/// metric is **not inferable from the tier**: every tier exists in both quantisations, which is
/// the whole point of searching binary and reranking int8. So the metric has to travel with the
/// number.
///
/// `similarity` is the only rankable field: normalised to 0…1, higher is nearer, whatever
/// produced it. `rawValue` keeps what was actually measured, for display and for debugging a
/// ranker.
public struct TierMatch: Codable, Hashable, Sendable {
    public enum Metric: String, Codable, Sendable {
        /// Bit distance over sign bits. Lower is nearer.
        case hamming
        /// Dot product over L2-normalised vectors. Higher is nearer.
        case cosine
    }

    /// 0…1, higher is nearer. The only field anything may sort by.
    public let similarity: Double
    /// What was measured, in its own units — a Hamming count, or a dot product.
    public let rawValue: Double
    public let metric: Metric
    /// Which quantisation produced it, since one tier is searched in both.
    public let quantization: String

    public init(similarity: Double, rawValue: Double, metric: Metric, quantization: String) {
        self.similarity = similarity
        self.rawValue = rawValue
        self.metric = metric
        self.quantization = quantization
    }

    /// Builds a match from a Hamming distance, normalising against the vector width so the
    /// result is comparable with a cosine match.
    public static func hamming(_ distance: Int, bits: Int) -> TierMatch {
        TierMatch(
            similarity: bits > 0 ? 1.0 - (Double(distance) / Double(bits)) : 0,
            rawValue: Double(distance),
            metric: .hamming,
            quantization: "binary"
        )
    }

    /// Builds a match from a dot product over L2-normalised vectors, mapping −1…1 onto 0…1.
    public static func cosine(_ dot: Double) -> TierMatch {
        TierMatch(
            similarity: (dot + 1) / 2,
            rawValue: dot,
            metric: .cosine,
            quantization: "int8"
        )
    }
}

/// Everything known about why this result is here, carried with the result.
public struct Evaluation: Codable, Sendable {
    /// Per tier that matched. A paper can be hit by its claim vector and its abstract vector at
    /// different nearnesses, and which one fired is meaningful — so this is a map rather than one
    /// number. Empty for an entity-only match, which is a real case: a result can match purely on
    /// shared Q-numbers with no vector hit at all.
    public let tierMatches: [IndexTier: TierMatch]
    public let entityOverlap: EntityOverlap
    public let citations: CitationSignal?
    /// The fused score the index actually ordered by. Exposed so a caller can see that the
    /// displayed order is NOT the ANN's order — if the entity and citation signals never moved
    /// anything, they would not be worth computing.
    public let rank: Double

    public init(
        tierMatches: [IndexTier: TierMatch] = [:],
        entityOverlap: EntityOverlap,
        citations: CitationSignal? = nil,
        rank: Double
    ) {
        self.tierMatches = tierMatches
        self.entityOverlap = entityOverlap
        self.citations = citations
        self.rank = rank
    }

    /// The nearest tier hit, for a face that wants one number. Compares `similarity`, which is
    /// the only field on which "nearest" is well defined across metrics — the predecessor of this
    /// property took `min()` over mixed Hamming and cosine values and was wrong whenever both
    /// fired.
    public var bestMatch: (tier: IndexTier, match: TierMatch)? {
        tierMatches.max { $0.value.similarity < $1.value.similarity }
            .map { (tier: $0.key, match: $0.value) }
    }

    /// The nearest tier's normalised similarity, 0…1.
    public var bestSimilarity: Double? { bestMatch?.match.similarity }
}

public struct IndexResult: Codable, Sendable, Identifiable {
    public let id: ResultID
    /// Every tier that matched this result — a set, because claim and abstract can both fire on
    /// one paper. Emitting two results with the same `ResultID` instead would break `Identifiable`
    /// and therefore SwiftUI `ForEach`; deduplicating without this would silently lose which
    /// signal found it. Empty for an entity-only match.
    public let matchedTiers: Set<IndexTier>
    public let title: String
    public let authors: [String]
    public let year: Int?
    /// The contribution sentences. This is the margin column's display line, and it needs no LLM
    /// to produce.
    public let claim: ClaimSpan?
    /// Present only for a paragraph-tier match.
    public let passage: Passage?
    public let entities: [EntityID]
    public let url: URL?
    public let evaluation: Evaluation

    public init(
        id: ResultID,
        matchedTiers: Set<IndexTier> = [],
        title: String,
        authors: [String] = [],
        year: Int? = nil,
        claim: ClaimSpan? = nil,
        passage: Passage? = nil,
        entities: [EntityID] = [],
        url: URL? = nil,
        evaluation: Evaluation
    ) {
        self.id = id
        self.matchedTiers = matchedTiers
        self.title = title
        self.authors = authors
        self.year = year
        self.claim = claim
        self.passage = passage
        self.entities = entities
        self.url = url
        self.evaluation = evaluation
    }
}

/// One work that cites another.
///
/// Deliberately not an `IndexResult`: a citer list answers no query, so there is no distance and
/// no fused rank, and `IndexResult.evaluation` is non-optional. Returning results here would mean
/// synthesising a rank that is plausible and wrong — the one thing this API is otherwise careful
/// never to do.
public struct CitationRef: Codable, Sendable, Identifiable {
    public let id: ResultID
    public let title: String
    public let authors: [String]
    public let year: Int?
    public let url: URL?
    /// The citing sentence, where the pipeline captured it. This is the "citance" — what the
    /// citing author said this work contributed, which is often sharper than the abstract.
    public let citance: String?

    public init(
        id: ResultID,
        title: String,
        authors: [String] = [],
        year: Int? = nil,
        url: URL? = nil,
        citance: String? = nil
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.year = year
        self.url = url
        self.citance = citance
    }
}

// MARK: - The response

/// How the topic moved since the previous sentence — the sawtooth signal from
/// `CONCEPT_TOPOLOGY.md`. The three readings there stay separate: depth is complexity, the
/// sawtooth is a page boundary, divergence is lateral.
public struct TopicMovement: Codable, Sendable {
    /// Raw distance between this sentence's vector and the previous one's.
    public let distance: Double

    public enum Reading: String, Codable, Sendable {
        /// Same ground.
        case steady
        /// Descending into detail. Explicitly NOT a page boundary — descending is the one place a
        /// page should not break.
        case deepening
        /// Upward reset followed by descent into a different sub-branch. THIS is the page
        /// boundary.
        case reset
        /// Lateral — material that does not belong to the established threads.
        case lateral
    }

    /// Nil when the reading cannot be computed: telling `reset` from `lateral` needs the concept
    /// closure, which the client pack does not carry. Nil means "not measured", and a caller must
    /// not render it as `steady`.
    public let reading: Reading?

    public init(distance: Double, reading: Reading? = nil) {
        self.distance = distance
        self.reading = reading
    }
}

/// What was actually searched, versus what was asked for. Lets a face explain a thin result set
/// instead of looking broken — the difference between "nothing matched" and "you have not
/// downloaded the paragraph tier".
public struct Coverage: Codable, Sendable {
    public let corporaSearched: Set<Corpus>
    public let tiersSearched: Set<IndexTier>
    public let tiersRequestedButMissing: Set<IndexTier>
    /// Whether a citation signal could have been produced for THIS query. Narrower than
    /// `IndexCapabilities.citationIndexAvailable`, which describes the index as a whole: a query
    /// restricted to a corpus with no citation rows reports false here while the index reports
    /// true. **When they disagree, this one wins** — it is the one scoped to what was asked.
    public let citationIndexAvailable: Bool

    public init(
        corporaSearched: Set<Corpus>,
        tiersSearched: Set<IndexTier>,
        tiersRequestedButMissing: Set<IndexTier> = [],
        citationIndexAvailable: Bool
    ) {
        self.corporaSearched = corporaSearched
        self.tiersSearched = tiersSearched
        self.tiersRequestedButMissing = tiersRequestedButMissing
        self.citationIndexAvailable = citationIndexAvailable
    }
}

public struct IndexResponse: Codable, Sendable {
    /// Ordered by `evaluation.rank`, descending. Callers slice; they do not re-sort.
    public let results: [IndexResult]
    /// Present only when the query carried a `previousVector`.
    public let topicMovement: TopicMovement?
    public let coverage: Coverage

    public init(results: [IndexResult], topicMovement: TopicMovement? = nil, coverage: Coverage) {
        self.results = results
        self.topicMovement = topicMovement
        self.coverage = coverage
    }
}

// MARK: - Capabilities

/// What this index is and what it holds. Read once at open; also the compatibility gate.
public struct IndexCapabilities: Codable, Sendable {
    /// Per corpus, per tier, what that collection was built with. There is no index-wide model or
    /// dimension, because corpora are installed independently — see `CollectionStamp`.
    public let collections: [Corpus: [IndexTier: CollectionStamp]]
    /// Must match the client's concept-pack rule, or every entity lookup misses.
    public let surfaceNormalisation: String
    /// Determined from a row count or an explicit flag, **never** from the presence of a
    /// `citation_edges` table — see `CitationSignal`.
    public let citationIndexAvailable: Bool
    /// True when queries leave the device. A face may want to say so before sending a draft.
    public let isRemote: Bool

    public init(
        collections: [Corpus: [IndexTier: CollectionStamp]],
        surfaceNormalisation: String,
        citationIndexAvailable: Bool,
        isRemote: Bool
    ) {
        self.collections = collections
        self.surfaceNormalisation = surfaceNormalisation
        self.citationIndexAvailable = citationIndexAvailable
        self.isRemote = isRemote
    }

    public var installedCorpora: Set<Corpus> { Set(collections.keys) }

    public func installedTiers(for corpus: Corpus) -> Set<IndexTier> {
        Set(collections[corpus]?.keys ?? [:].keys)
    }

    /// Which corpora carry a given tier — "who has a claim tier", asked at least as often as
    /// "what does arXiv have".
    ///
    /// A computed accessor rather than a second keying of `collections`, because corpus is the
    /// unit that actually arrives and gets deleted: a download installs a corpus, and a tier is
    /// a thing a corpus has. Keying tier-first would make the storage shape disagree with the
    /// packaging shape to save a dictionary walk over at most a handful of corpora.
    public func corpora(withTier tier: IndexTier) -> Set<Corpus> {
        Set(collections.filter { $0.value.keys.contains(tier) }.keys)
    }

    public var isEmpty: Bool { collections.isEmpty }
}

// MARK: - The protocols

/// The whole contract: one method that matters, plus the two things a face needs to render an
/// honest empty state.
public protocol ResearchIndex: Sendable {
    func capabilities() async throws -> IndexCapabilities

    func search(_ query: IndexQuery) async throws -> IndexResponse

    /// Reverse citations — who cites this. The chat face's third pane. Separate from `search`
    /// because it is a different question, asked about one result, usually on demand.
    func citers(of id: ResultID, limit: Int) async throws -> [CitationRef]
}

/// The on-device note. Human faces only.
///
/// Deliberately not part of `ResearchIndex`: an agent is the summariser and should never pay for
/// this, and the schedule differs — after a typing pause, over at most three results, cached by
/// `ResultID` so a result that reappears in the next sentence costs nothing.
public protocol ResultAnnotator: Sendable {
    /// One line on how this result relates to the paragraph being written. A small job by design:
    /// the result's own `claim` already says what the paper contributes, so the model is asked
    /// only for the relationship.
    func note(for result: IndexResult, inContextOf paragraph: String) async throws -> String
}

/// The fourth signal — declared so it is not forgotten, and kept out of the text API.
///
/// Equation, data and algorithm similarity is a separate index: a different embedding space
/// (structure, not prose), its own extraction step (LaTeX out of arXiv source), and its own
/// ranker, because "these two equations are the same shape" is not a cosine distance over prose.
public protocol StructureIndex: Sendable {
    func similar(to latex: String, limit: Int) async throws -> [IndexResult]
}

// MARK: - Dictionary keys on the wire

//  `[IndexTier: Double]` and `[Corpus: [IndexTier: CollectionStamp]]` would otherwise encode as
//  flat alternating arrays — Swift's fallback for a dictionary whose key is neither `String` nor
//  `Int`. That is a hostile wire format for a pipeline written in Python, which will produce and
//  consume these as JSON objects. `CodingKeyRepresentable` makes them encode as real object keys.

extension IndexTier: CodingKeyRepresentable {
    public var codingKey: any CodingKey { StringKey(rawValue) }

    public init?<Key: CodingKey>(codingKey: Key) {
        self.init(rawValue: codingKey.stringValue)
    }
}

extension Corpus: CodingKeyRepresentable {
    public var codingKey: any CodingKey { StringKey(rawValue) }

    public init?<Key: CodingKey>(codingKey: Key) {
        self.init(rawValue: codingKey.stringValue)
    }
}

/// A coding key that is just a string. Needed because `CodingKeyRepresentable` hands back a
/// `CodingKey` and the synthesised keys of a struct are not reusable here.
private struct StringKey: CodingKey {
    let stringValue: String
    var intValue: Int? { nil }

    init(_ stringValue: String) { self.stringValue = stringValue }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { return nil }
}

// MARK: - Errors

public enum IndexError: Error, Sendable, CustomStringConvertible {
    /// A query vector, or an installed collection, disagrees with this build.
    case incompatible(expected: String, found: String)
    /// Nothing is installed for the requested corpus.
    case corpusNotInstalled(Corpus)
    /// The index exists but is not readable.
    case unavailable(String)

    public var description: String {
        switch self {
        case .incompatible(let expected, let found):
            return "index expects \(expected) but was given \(found); every distance would be "
                + "plausible and wrong, so the query was refused"
        case .corpusNotInstalled(let corpus):
            return "no collection installed for corpus '\(corpus)'"
        case .unavailable(let detail):
            return "research index unavailable: \(detail)"
        }
    }
}
