//
//  Concept.swift
//  Common
//
//  The vocabulary a concept store speaks. See Common/Documentation/CONCEPT_TOPOLOGY.md for what
//  the three readings of a document's concept walk — depth, the sawtooth, divergence — do with it.
//
//  These types deliberately hold no Wikidata-specific machinery beyond the qid. A concept here is
//  an identifier, a label, and a position in a subclass hierarchy; nothing in the readings needs
//  more than that, and anything that does can be looked up by qid when the need is real.
//

import Foundation

// MARK: - Concept

/// One node in the concept hierarchy.
///
/// `qid` is the **bare** Wikidata id — `"Q42"`, not `"wd:Q42"`. Two conventions are already in
/// the tree and they disagree: `RichDoc.Attributes.entityPayload` carries a bare qid for a
/// `concept` span, while `ConceptProfile` keys its weights the way the S451 index keys them,
/// `"wd:Q42"`. Rather than pick a winner and silently break one of them, this type stores the
/// bare form — which is what the server's `concepts.qid` and `document_concepts.qid` columns
/// hold — and offers `indexKey` for the prefixed one.
public struct Concept: Sendable, Equatable, Codable {
    public let qid: String
    public let label: String
    public let description: String?

    public init(qid: String, label: String, description: String? = nil) {
        self.qid = qid
        self.label = label
        self.description = description
    }

    /// The prefixed form the search index and `ConceptProfile` use.
    public var indexKey: String { "wd:" + qid }
}

// MARK: - Candidates

/// How a surface form reached a concept. The tagger scores with this; the store does not,
/// because how good a match is depends on the surrounding text, which the store cannot see.
public enum ConceptMatchKind: String, Sendable, Equatable, Codable {
    /// The form is the concept's canonical label.
    case canonicalLabel
    /// The form is one of the concept's aliases.
    case alias
}

/// One concept a surface form could mean. Several of these for one form is the normal case, not
/// an error — *May*, *Turkey* and *Mercury* each have a handful, and resolving them is a decision
/// made above the store.
public struct ConceptCandidate: Sendable, Equatable, Codable {
    public let qid: String
    public let kind: ConceptMatchKind

    public init(qid: String, kind: ConceptMatchKind) {
        self.qid = qid
        self.kind = kind
    }
}

/// A candidate with the tagger's confidence attached.
public struct ScoredConcept: Sendable, Equatable, Codable {
    public let qid: String
    public let kind: ConceptMatchKind
    /// 0…1. See `ConceptTagger.Options` for what goes into it — the weights are a starting
    /// calibration, not a measured one.
    public let confidence: Double

    public init(qid: String, kind: ConceptMatchKind, confidence: Double) {
        self.qid = qid
        self.kind = kind
        self.confidence = confidence
    }
}

// MARK: - A tagged span

/// A span of text the tagger believes names a concept.
///
/// `candidates` is ordered best-first and is **never** narrowed to one by looking at what the rest
/// of the document is about. That would be fit-to-branch disambiguation, which is the divergence
/// test with its sign flipped — use it and divergence becomes undetectable by construction,
/// because every instance of the thing being measured has been tidied away. See
/// `CONCEPT_TOPOLOGY.md`, "The trap".
public struct ConceptMatch: Sendable, Equatable {
    /// Character range in the text that was tagged, as UTF-16 offsets so it converts to an
    /// `NSRange` without recomputation — the editor's carrier is an `NSAttributedString`.
    public let range: Range<Int>
    /// The text as it appeared, before normalisation.
    public let surfaceForm: String
    /// How many words the form spans. A multi-word form is far less likely to be coincidental,
    /// which is most of why the tagger trusts it more.
    public let wordCount: Int
    /// Best first.
    public let candidates: [ScoredConcept]

    public init(range: Range<Int>, surfaceForm: String, wordCount: Int, candidates: [ScoredConcept]) {
        self.range = range
        self.surfaceForm = surfaceForm
        self.wordCount = wordCount
        self.candidates = candidates
    }

    /// The reading the tagger would pick if forced. Callers that care about divergence should
    /// look at `isAmbiguous` first and skip rather than take this.
    public var best: ScoredConcept? { candidates.first }

    /// More than one concept claims this form. A caller measuring divergence must treat an
    /// ambiguous span as no evidence, because a wrong qid and a genuine lateral jump look
    /// identical from downstream.
    public var isAmbiguous: Bool { candidates.count > 1 }

    public var nsRange: NSRange { NSRange(location: range.lowerBound, length: range.count) }
}
