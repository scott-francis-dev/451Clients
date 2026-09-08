import Foundation

/// A reader's concept affinities, keyed exactly the way the S451 index keys them:
/// `wd:Q596284` (Wikidata entity) or `unresolved:Culture.Philosophy_and_religion` (ORES topic).
///
/// This type is deliberately inert. It holds weights and scores against them; it has no
/// persistence, no `Codable` conformance and no network path. That is the point rather than an
/// omission. The server stopped ranking by reader context — `contextBoost` comes back `0` now —
/// so that nothing about who is asking has to leave the device. A profile that could serialize
/// itself somewhere convenient would walk that back one storage layer over.
///
/// The two open questions, neither of which this type answers:
///
/// 1. **How the profile gets built.** Nothing populates it yet. Whatever does — opening a
///    document, citing one, dwelling on one — is what actually makes it a behavioural record,
///    and is worth deciding deliberately rather than by whichever call site is nearest.
/// 2. **Whether a public viewpoint and a private reading history are one object or two.** They
///    are different custody tiers: one is something a reader might publish, the other is
///    something that should not survive the device. Modelling them as one type here would
///    conflate them by default.
public struct ConceptProfile: Sendable, Equatable {
    /// Concept key → affinity weight. Unbounded and unnormalised; see `affinity(for:)`.
    public private(set) var weights: [String: Double]

    public init(weights: [String: Double] = [:]) {
        self.weights = weights
    }

    public var isEmpty: Bool { weights.isEmpty }

    /// How well a document's concept list matches this profile.
    ///
    /// Normalised by `sqrt(count)` rather than by `count`: a document about six things the
    /// reader cares about should outrank one about a single such thing, but not six times over.
    /// An unnormalised sum would mostly reward documents with long concept lists, which is a
    /// property of the indexer, not of the reader's interest.
    ///
    /// Concepts absent from the profile contribute nothing — they neither help nor penalise.
    public func affinity(for concepts: [String]) -> Double {
        guard !concepts.isEmpty else { return 0 }
        let matched = concepts.reduce(0.0) { $0 + (weights[$1] ?? 0) }
        return matched / Double(concepts.count).squareRoot()
    }

    /// Fold a document's concepts into the profile.
    ///
    /// In-memory only, by design — this is the seam where a persistence decision would land,
    /// and it is left unmade. See the type's note (1) above.
    public mutating func reinforce(_ concepts: [String], by amount: Double = 1.0) {
        for concept in concepts {
            weights[concept, default: 0] += amount
        }
    }
}
