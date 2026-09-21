//
//  ConceptDecoration.swift
//  Common
//
//  What the editor draws over a tagged span, said semantically — no colours, no geometry.
//

import Foundation

/// A span the editor should mark, and why.
///
/// ## Derived, never stored
///
/// A decoration is computed from the live match set and thrown away. It is deliberately **not**
/// written into the attributed string, and that is not fastidiousness — `RichTextCodec` reads any
/// nonzero `.underlineStyle` back as `Attributes.underline = true`, so an underline drawn to show
/// a provisional finding would be encoded into the document as *author formatting* on the next
/// save. The author would have applied underline they never asked for, to words they did not
/// choose, and it would survive every round trip after that.
///
/// The underlying point is larger than the bug: a tag is a finding **about** the text, not
/// formatting **of** it. Text storage is for what the author wrote. This is for what we noticed.
///
/// ## The one thing that is stored
///
/// When the author accepts a reading, that *is* a fact about the document, and it goes where facts
/// about spans already go — `TextRun.attrs.entityType` = `"concept"` with the qid in
/// `entityPayload`. `confirmedAttributes(for:)` builds exactly that. So `.confirmed` is the only
/// state that survives a save, which is also what makes author confirmation usable as a
/// disambiguation source: it is the one signal that persists.
///
/// ## Two channels, not one
///
/// `kind` and `state` are orthogonal and want different visual channels. A colour per "pin type"
/// that has to carry both will run out: four entity kinds times three states is twelve colours
/// nobody can tell apart. Kind is the natural colour axis — it is a category with no ordering.
/// State is an ordering (unsure → sure) and reads better as fill, weight or shape.
///
/// This type takes no position on which is which. It only refuses to collapse them.
public struct ConceptDecoration: Sendable, Equatable {

    /// How sure we are, and who decided.
    public enum State: Sendable, Equatable {
        /// One sense, taken provisionally. Nothing contests it; the author need not look.
        case provisional
        /// Genuinely different senses — `AmbiguityAnalysis.isCrossBranch`. **The only state that
        /// asks the author for something**, and so the only one that has earned a treatment
        /// distinct enough to interrupt. Narrowing this from document context is forbidden; see
        /// `CONCEPT_TOPOLOGY.md`.
        case contested(alternatives: Int)
        /// The author accepted a reading. Persisted, and the strongest evidence available.
        case confirmed
    }

    public let range: Range<Int>
    public let kind: EntityKind
    public let state: State
    /// The reading being shown. Nil when contested and nothing has been chosen — showing one of
    /// several senses as though it were the answer is what the contested state exists to avoid.
    public let qid: String?
    /// What to call it, if the UI wants to say. Nil for a concept the pack holds structurally but
    /// has no English label for.
    public let label: String?

    public init(range: Range<Int>, kind: EntityKind, state: State, qid: String?, label: String?) {
        self.range = range
        self.kind = kind
        self.state = state
        self.qid = qid
        self.label = label
    }

    public var nsRange: NSRange { NSRange(location: range.lowerBound, length: range.count) }

    /// Whether this is worth pulling the author's attention to. Exactly the contested case —
    /// a decoration that shouts on every tagged word spends the author's attention on the tags
    /// that did not need it, which is the one budget this feature can actually overdraw.
    public var wantsAttention: Bool {
        if case .contested = state { return true }
        return false
    }
}

public extension ConceptStore {

    /// Decorations for a block's current matches.
    ///
    /// `confirmed` carries the qids the author has already accepted, keyed by the span they sit
    /// on — normally read off `TextRun.attrs.entityType` when the block was loaded. A confirmed
    /// span is reported as confirmed even when the tagger would now read it differently: the
    /// author decided, and a later pack update is not grounds to overrule them silently.
    func decorations(
        for matches: [ConceptMatch],
        confirmed: [Range<Int>: String] = [:],
        kind: EntityKind = .concept,
        sameSenseWithin: Int = 4
    ) -> [ConceptDecoration] {
        matches.map { match in
            if let qid = confirmed[match.range] {
                return ConceptDecoration(
                    range: match.range,
                    kind: kind,
                    state: .confirmed,
                    qid: qid,
                    label: concept(qid)?.label
                )
            }

            let analysis = ambiguity(of: match, sameSenseWithin: sameSenseWithin)
            if analysis.isCrossBranch {
                return ConceptDecoration(
                    range: match.range,
                    kind: kind,
                    state: .contested(alternatives: analysis.clusters.count),
                    qid: nil,
                    label: nil
                )
            }

            // One sense. Several readings inside it differ only in specificity, and the
            // provisional pick is the most general — see AmbiguityAnalysis.
            let reading = analysis.provisional
            return ConceptDecoration(
                range: match.range,
                kind: kind,
                state: .provisional,
                qid: reading?.qid,
                label: reading.flatMap { concept($0.qid)?.label }
            )
        }
    }
}

public extension ConceptDecoration {

    /// The attributes to write onto a run when the author accepts this reading.
    ///
    /// The one moment any of this touches the document. Returns nil when there is nothing to
    /// confirm — a contested span with no chosen reading has not been decided, and writing a
    /// guess would launder it into a fact.
    static func confirmedAttributes(qid: String, kind: EntityKind = .concept) -> (entityType: String, entityPayload: JSONValue) {
        (entityType: kind.rawValue, entityPayload: .string(qid))
    }

    /// This decoration's confirmation, if it has a reading to confirm.
    var confirmation: (entityType: String, entityPayload: JSONValue)? {
        guard let qid else { return nil }
        return Self.confirmedAttributes(qid: qid, kind: kind)
    }
}
