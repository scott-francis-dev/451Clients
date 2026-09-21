//
//  AmbiguityAnalysis.swift
//  Common
//
//  Telling apart the two kinds of ambiguity, because one may be resolved from context and the
//  other may not.
//

import Foundation

/// How the readings of one surface form relate to each other.
///
/// `CONCEPT_TOPOLOGY.md` says disambiguation must not prefer the reading that fits the document's
/// established threads, because fit-to-branch is the divergence test with its sign flipped. That
/// is true, and stated that flatly it forbids too much. The real pack shows why — `bishop` is
/// claimed by 28 concepts, and they are **two different situations at once**:
///
/// - `Q134` is the chess piece: minor piece, long-range piece, game piece.
/// - `Q29182` is the cleric: ordained minister, priest, head of a diocese.
/// - and then 26 specialisations of the cleric — Latin Catholic bishop, Protestant bishop,
///   Coptic Orthodox bishop — several of which are ancestors of each other.
///
/// Choosing between the chess piece and the cleric is choosing a *branch*, and doing that by fit
/// destroys the divergence signal. Choosing between "bishop" and "Latin Catholic bishop" is
/// choosing a *depth within one branch*, which is not the same act at all: both readings have the
/// same ancestry, so neither can be the lateral jump divergence looks for, and picking either
/// leaves the measurement unchanged.
///
/// So the rule is not "never use context". It is **never use context to cross a cluster
/// boundary**, and inside a cluster use whatever you like.
public struct AmbiguityAnalysis: Sendable, Equatable {

    /// One sense. Several members means the same idea at different specificities.
    public struct Cluster: Sendable, Equatable {
        public let candidates: [ScoredConcept]
        /// The most general member — the safe reading when nothing else decides. Nil only if the
        /// cluster's members have no shared ancestor the pack knows, which a partial pack allows.
        public let mostGeneral: String?

        public init(candidates: [ScoredConcept], mostGeneral: String?) {
            self.candidates = candidates
            self.mostGeneral = mostGeneral
        }
    }

    /// Ordered by the best confidence in each.
    public let clusters: [Cluster]

    public init(clusters: [Cluster]) { self.clusters = clusters }

    /// Genuinely distinct senses. **A disambiguator may not choose between these from document
    /// context.** It may choose from sentence-local language, or ask the author, or leave it open.
    public var isCrossBranch: Bool { clusters.count > 1 }

    /// One sense, recorded at more than one specificity. Free to narrow however you like.
    public var isWithinBranchOnly: Bool { clusters.count == 1 && clusters[0].candidates.count > 1 }

    public var isUnambiguous: Bool { clusters.count == 1 && clusters[0].candidates.count == 1 }

    /// The reading to take when nothing has disambiguated yet: the most general member of the
    /// best-scoring cluster. General rather than specific on purpose — over-specifying a concept
    /// is a claim about the text that the text has not made.
    public var provisional: ScoredConcept? {
        guard let cluster = clusters.first else { return nil }
        if let general = cluster.mostGeneral,
           let match = cluster.candidates.first(where: { $0.qid == general }) {
            return match
        }
        return cluster.candidates.first
    }
}

public extension ConceptStore {

    /// Group a match's candidates into senses.
    ///
    /// Single-linkage over `distance`: two readings are the same sense if they sit within
    /// `sameSenseWithin` hops of each other through their shared ancestry, and clusters merge
    /// transitively. Single-linkage because a chain of specialisations — bishop → Greek Catholic
    /// bishop → Ukrainian Greek Catholic bishop — is one sense even though its ends are far
    /// apart, and complete-linkage would split it.
    ///
    /// The default of four hops is calibrated against the pack rather than picked: the clerical
    /// `bishop` readings sit two apart through "western bishop", and the chess piece is far
    /// enough from any of them that no threshold in this range confuses the two. A candidate the
    /// pack does not hold clusters alone, which is the safe answer — unknown ancestry is not
    /// evidence of shared ancestry.
    func ambiguity(of candidates: [ScoredConcept], sameSenseWithin: Int = 4) -> AmbiguityAnalysis {
        guard !candidates.isEmpty else { return AmbiguityAnalysis(clusters: []) }

        var groups: [[ScoredConcept]] = []
        for candidate in candidates {
            // Every group this candidate is close to; they all merge, since closeness to any
            // member makes it the same sense under single linkage.
            let joined = groups.indices.filter { index in
                groups[index].contains { other in
                    guard let d = distance(candidate.qid, other.qid) else { return false }
                    return d <= sameSenseWithin
                }
            }
            if joined.isEmpty {
                groups.append([candidate])
            } else {
                var merged = [candidate]
                for index in joined { merged += groups[index] }
                for index in joined.sorted(by: >) { groups.remove(at: index) }
                groups.append(merged)
            }
        }

        let clusters = groups
            .map { members in
                AmbiguityAnalysis.Cluster(
                    candidates: members.sorted { $0.confidence > $1.confidence },
                    mostGeneral: shallowest(members.map(\.qid))
                )
            }
            .sorted { ($0.candidates.first?.confidence ?? 0) > ($1.candidates.first?.confidence ?? 0) }

        return AmbiguityAnalysis(clusters: clusters)
    }

    /// Convenience over a whole match.
    func ambiguity(of match: ConceptMatch, sameSenseWithin: Int = 4) -> AmbiguityAnalysis {
        ambiguity(of: match.candidates, sameSenseWithin: sameSenseWithin)
    }

    /// The most general of a set — smallest depth. Ties broken by qid so the answer is stable
    /// across runs; an unstable provisional reading would make the UI flicker between equals.
    private func shallowest(_ qids: [String]) -> String? {
        qids.compactMap { qid in depth(of: qid).map { (qid, $0) } }
            .min { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }?
            .0
    }
}
