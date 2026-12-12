//
//  BlockConceptTagging.swift
//  thesis
//
//  Drives LiveConceptTagger for one text block while it is edited, and owns the confirm flow.
//

import Combine
import Foundation
import NaturalLanguage
import SwiftUI

#if canImport(UIKit)
import UIKit
/// The concrete text view a block editor hands over — RichTextKit's view is a subclass.
typealias BlockTextView = UITextView
#elseif canImport(AppKit)
import AppKit
typealias BlockTextView = NSTextView
#endif

/// Pipeline visibility: every stage of tagging logs, so "no pins showing" is
/// diagnosable from the console — pack missing? no matches? renderer mute?
/// write failed? — instead of guesswork.
enum ConceptTagLog {
    static func log(_ message: String) {
        print("🏷️ [ConceptTags] \(message)")
    }
}

/// One reading the author can pick in the tag popover.
struct ConceptChoice: Identifiable {
    let qid: String
    let label: String
    let detail: String?
    var id: String { qid }
}

/// A tapped pin, carried to the popover that lets the author confirm or choose a reading.
struct ConceptTagSelection: Identifiable {
    let id = UUID()
    let decoration: ConceptDecoration
    /// The readings on offer: one for a provisional or confirmed pin, one per sense for a
    /// contested one.
    let choices: [ConceptChoice]
    /// Where the pin sits, in the editor's coordinate space, for popover anchoring.
    let anchor: CGRect
}

/// What a platform pin renderer must do; the controller below stays platform-neutral.
@MainActor
protocol ConceptPinRendering: AnyObject {
    var onTap: ((ConceptDecoration, CGRect) -> Void)? { get set }
    /// What a transient callout should say about a decoration — the sense, not the word back
    /// again. Supplied by the controller, which can reach the store; renderers only draw.
    var calloutText: ((ConceptDecoration) -> String)? { get set }
    func setDecorations(_ decorations: [ConceptDecoration], flash: [Range<Int>])
    func tearDown()
}

/// Maintains live concept tags for one `DocumentBlock` while it is being edited.
///
/// Owns a `LiveConceptTagger`, recomputes `ConceptDecoration`s at word boundaries, and hands them
/// to a platform renderer over the block's text view. Decorations are drawn and thrown away,
/// never written into the attributed string — see `ConceptDecoration` for why. The only write is
/// `confirm(qid:for:)`, which puts `.entityType`/`.entityPayload` on the run in exactly the shape
/// `RichTextCodec` persists.
@MainActor
final class BlockConceptTagging: ObservableObject {

    /// The pack, opened once for the whole app — a downloaded one if the user has installed one,
    /// otherwise whatever this build shipped with. Nil means tagging is off, and every entry
    /// point below checks and does nothing.
    private static let sharedStore: SQLiteConceptStore? = {
        let store = SQLiteConceptStore.resolved()
        if store == nil {
            // Three different states, and they need three different messages: nothing to open,
            // versus a file that would not open. The second is the one worth chasing.
            let candidates = ConceptPackStore.candidates()
            ConceptTagLog.log(candidates.isEmpty
                ? "TAGGING OFF — no concept pack installed and none in the app bundle."
                : "TAGGING OFF — \(candidates.count) pack(s) found "
                    + "(\(candidates.map(\.lastPathComponent).joined(separator: ", "))) "
                    + "but none opened. See the rejection logged above.")
        } else {
            let source = ConceptPackStore.installedPack() == nil ? "bundled" : "installed"
            ConceptTagLog.log("Concept pack opened (\(source)) — tagging is on.")
        }
        return store
    }()

    /// The tapped pin, while its popover is up.
    @Published var selection: ConceptTagSelection?

    /// Fired after a confirm/remove writes attributes into the text storage, so the owning view
    /// can push the storage back through its binding. RichTextKit's editor never reads the
    /// binding after setup, so the storage is the live copy and the binding is the persisted one.
    var onStorageEdited: (() -> Void)?

    private let store: SQLiteConceptStore? = BlockConceptTagging.sharedStore
    private var live: LiveConceptTagger?
    private weak var textView: BlockTextView?
    private var pins: ConceptPinRendering?

    // MARK: - Wiring

    /// Current text storage as an attributed string, for pushing back into the block binding.
    var editedText: NSAttributedString? {
        storage.map { NSAttributedString(attributedString: $0) }
    }

    /// Install over the block's text view. Called from the editor's `viewConfiguration`, so it
    /// runs once per text view lifetime; a block that deactivates and reactivates gets a fresh
    /// view and a fresh renderer, but keeps this controller and its tagger.
    func attach(to textView: BlockTextView) {
        guard let store else { return }
        guard self.textView !== textView else { return }

        pins?.tearDown()
        self.textView = textView

        #if canImport(UIKit)
        let pins = ConceptPinOverlayView(host: textView)
        #elseif canImport(AppKit)
        let pins = ConceptPinMacRenderer(host: textView)
        #endif
        pins.onTap = { [weak self] decoration, anchor in
            self?.select(decoration, anchor: anchor)
        }
        pins.calloutText = { [weak self] decoration in
            self?.senseText(for: decoration) ?? decoration.label ?? "concept"
        }
        self.pins = pins

        if live == nil {
            live = LiveConceptTagger(tagger: ConceptTagger(store: store))
        }
        live?.rescan(plainText)
        ConceptTagLog.log("attach: \(plainText.count) chars, renderer \(String(describing: type(of: pins))), initial scan → \(live?.currentMatches.count ?? 0) candidate span(s)")
        refreshDecorations(flash: [])
    }

    /// Call on every text change. Cheap when the author is mid-word — the tagger returns nil and
    /// nothing redraws.
    func noteTextChanged() {
        guard textView != nil, let live else { return }
        guard let update = live.textDidChange(plainText, cursor: caret) else { return }
        ConceptTagLog.log("rescan (\(update.wasFullRescan ? "full" : "incremental")): \(live.currentMatches.count) match(es), \(update.appeared.count) new")
        // A paste re-tags the whole block; flashing every pin at once would read as an alarm.
        refreshDecorations(flash: update.wasFullRescan ? [] : update.appeared.map(\.range))
    }

    // MARK: - Confirmation

    /// The author accepted a reading — the one moment any of this touches the document.
    func confirm(qid: String, for decoration: ConceptDecoration) {
        guard let storage else { return }
        let range = decoration.nsRange
        guard NSMaxRange(range) <= storage.length else { return }

        let confirmation = ConceptDecoration.confirmedAttributes(qid: qid, kind: decoration.kind)
        var attributes: [NSAttributedString.Key: Any] = [.entityType: confirmation.entityType]
        if let data = try? JSONEncoder().encode(confirmation.entityPayload) {
            attributes[.entityPayload] = String(decoding: data, as: UTF8.self)
        }
        storage.addAttributes(attributes, range: range)

        // Verify the write by reading it back — "confirmed" must mean IN the string.
        let written = storage.attribute(.entityType, at: range.location, effectiveRange: nil) as? String
        ConceptTagLog.log(written != nil
            ? "confirm: \(qid) written at \(range) — verified in storage ✓"
            : "confirm: WRITE FAILED at \(range) — attribute absent after addAttributes")

        selection = nil
        onStorageEdited?()
        refreshDecorations(flash: [])
    }

    /// The author retracted a confirmed tag.
    func removeTag(for decoration: ConceptDecoration) {
        guard let storage else { return }
        let range = decoration.nsRange
        guard NSMaxRange(range) <= storage.length else { return }

        storage.removeAttribute(.entityType, range: range)
        storage.removeAttribute(.entityPayload, range: range)
        ConceptTagLog.log("removeTag: cleared \(range)")

        selection = nil
        onStorageEdited?()
        refreshDecorations(flash: [])
    }

    // MARK: - Decorations

    private func select(_ decoration: ConceptDecoration, anchor: CGRect) {
        selection = ConceptTagSelection(
            decoration: decoration,
            choices: choices(for: decoration),
            anchor: anchor
        )
    }

    private func choices(for decoration: ConceptDecoration) -> [ConceptChoice] {
        guard let store else { return [] }

        if case .contested = decoration.state {
            guard let match = live?.currentMatches.first(where: { $0.range == decoration.range })
            else { return [] }
            return store.ambiguity(of: match).clusters.compactMap { cluster in
                guard let qid = cluster.mostGeneral ?? cluster.candidates.first?.qid else { return nil }
                let concept = store.concept(qid)
                return ConceptChoice(qid: qid, label: concept?.label ?? qid, detail: concept?.description)
            }
        }

        guard let qid = decoration.qid else { return [] }
        let concept = store.concept(qid)
        return [ConceptChoice(
            qid: qid,
            label: decoration.label ?? concept?.label ?? qid,
            detail: concept?.description
        )]
    }

    // MARK: - Sense text

    /// What the callout pill says under a freshly tagged word. The word itself is right above the
    /// pill, so repeating it says nothing; the pill's job is to say **which sense** was read, so
    /// the author can tell godlike-divine from savant-divine without opening anything.
    func senseText(for decoration: ConceptDecoration) -> String {
        guard let store else { return decoration.label ?? "concept" }

        if case .contested = decoration.state {
            // The fork itself, not the fact that a fork exists.
            guard let match = live?.currentMatches.first(where: { $0.range == decoration.range })
            else { return "several readings" }
            let senses = store.ambiguity(of: match).clusters.compactMap { cluster -> String? in
                guard let qid = cluster.mostGeneral ?? cluster.candidates.first?.qid else { return nil }
                return senseDescriptor(for: qid, surface: match.surfaceForm)
            }
            switch senses.count {
            case 0: return "several readings"
            case 1: return senses[0] + "?"
            case 2: return "\(senses[0]) or \(senses[1])?"
            default: return "\(senses[0]), \(senses[1]) or \(senses.count - 2) more?"
            }
        }

        guard let qid = decoration.qid else { return decoration.label ?? "concept" }
        return senseDescriptor(for: qid, surface: surfaceText(of: decoration))
    }

    /// One reading, described by whichever field actually discriminates: the label when it is not
    /// just the typed word back again, else the immediate `P279` parent (the "a kind of" answer),
    /// else the pack's gloss.
    private func senseDescriptor(for qid: String, surface: String?) -> String {
        guard let store else { return qid }
        let concept = store.concept(qid)

        if let label = concept?.label, let surface,
           InMemoryConceptStore.normalise(label) != InMemoryConceptStore.normalise(surface) {
            return label
        }

        // Walk upward until a label says something new: some concepts' immediate parent shares
        // their label ("power" ⊂ "power"), which would put the typed word right back in the pill.
        let ancestry = store.ancestry(of: qid)
        let surfaceKey = surface.map { InMemoryConceptStore.normalise($0) }
        for hop in 1...3 {
            let labels = ancestry
                .filter { $0.value == hop }
                .keys.compactMap { store.concept($0)?.label }
                .filter { InMemoryConceptStore.normalise($0) != surfaceKey }
                .sorted()
            if let first = labels.first {
                return labels.count > 1 ? "\(first) · \(labels[1])" : first
            }
        }

        if let description = concept?.description, !description.isEmpty {
            return String(description.prefix(40))
        }
        return concept?.label ?? qid
    }

    private func surfaceText(of decoration: ConceptDecoration) -> String? {
        let text = plainText
        guard decoration.range.upperBound <= text.utf16.count else { return nil }
        return ConceptTagger.substring(of: text, utf16Range: decoration.range)
    }

    private func refreshDecorations(flash: [Range<Int>]) {
        guard let store, let live, let storage else { return }

        let matches = withheld(nounFiltered(live.currentMatches, in: plainText), in: plainText, caret: caret)
        let confirmed = confirmedSpans(in: storage)
        var decorations = store.decorations(for: matches, confirmed: confirmed.mapValues(\.qid))

        // A confirmed span the tagger no longer matches still shows as confirmed — the author
        // decided, and an edit or a pack update is not grounds to overrule them silently.
        let covered = Set(decorations.map(\.range))
        for (range, tag) in confirmed where !covered.contains(range) {
            decorations.append(ConceptDecoration(
                range: range,
                kind: tag.kind,
                state: .confirmed,
                qid: tag.qid,
                label: store.concept(tag.qid)?.label
            ))
        }

        if !decorations.isEmpty || !confirmed.isEmpty {
            ConceptTagLog.log("decorations → renderer: \(decorations.count) pin(s) (\(confirmed.count) confirmed in storage)")
        }
        let ordered = decorations.sorted { $0.range.lowerBound < $1.range.lowerBound }
        pins?.setDecorations(ordered, flash: flash)
        publishTrail(ordered)
        // The horizons see every refresh but run on their own debounce — a pause, not a keystroke.
        WritingHorizonEngine.shared.noteActiveBlock(text: plainText, caret: caret, decorations: ordered)
    }

    // MARK: - Hierarchy trail (left panel)

    private var chainCache: [String: [String]] = [:]

    /// Feed the sidebar: every tag of this block, most recent first, each with its ancestor
    /// chain. This is the after-the-fact view the pills cannot be — they fade, this stays.
    private func publishTrail(_ decorations: [ConceptDecoration]) {
        let entries = decorations.reversed().map { decoration -> ConceptTrail.Entry in
            let surface = surfaceText(of: decoration) ?? decoration.label ?? "?"
            let id = "\(decoration.range.lowerBound)-\(decoration.range.upperBound)-\(decoration.qid ?? "contested")"

            if case .contested = decoration.state {
                return ConceptTrail.Entry(
                    id: id, surface: surface, chain: [],
                    detail: senseText(for: decoration), state: decoration.state
                )
            }
            let chain = decoration.qid.map { hierarchyChain(for: $0) } ?? []
            return ConceptTrail.Entry(
                id: id, surface: surface, chain: chain,
                detail: decoration.label, state: decoration.state
            )
        }
        ConceptTrail.shared.update(entries, themes: themes(for: decorations))
    }

    // MARK: - Convergence (what the block is about)

    /// Cluster the block's resolved concepts by distance in the subclass lattice, and head each
    /// cluster with the deepest ancestor its members share. Runs over readings that are already
    /// settled — deliberately never fed back into disambiguation, which must stay sentence-local
    /// (see LiveConceptTagger): using "what the paragraph is about" to pick senses would erase
    /// the very signal that makes the trail worth keeping.
    private func themes(for decorations: [ConceptDecoration]) -> [ConceptTrail.Theme] {
        guard let store else { return [] }

        var seen = Set<String>()
        var qids: [String] = []
        for decoration in decorations {
            if case .contested = decoration.state { continue }
            guard let qid = decoration.qid, seen.insert(qid).inserted else { continue }
            qids.append(qid)
        }
        guard qids.count >= 2 else { return [] }

        // Greedy union by graph distance. The threshold is a first calibration, not a truth:
        // small enough that "planet" and "pope" stay apart, large enough that a city, a state
        // and an organization can still meet.
        let near = 10
        var clusters: [[String]] = []
        outer: for qid in qids.prefix(12) {
            for index in clusters.indices {
                if clusters[index].contains(where: { (graphDistance(qid, $0) ?? Int.max) <= near }) {
                    clusters[index].append(qid)
                    continue outer
                }
            }
            clusters.append([qid])
        }

        return clusters
            .filter { $0.count >= 2 }
            .compactMap { cluster -> ConceptTrail.Theme? in
                guard let (ancestor, depth) = deepestCommonAncestor(of: cluster),
                      depth >= 2,   // a root like "entity" is true of everything and says nothing
                      let label = store.concept(ancestor)?.label
                else { return nil }
                let members = cluster.compactMap { qid -> ConceptTrail.Theme.Member? in
                    guard let hops = ancestryCached(qid)[ancestor] else { return nil }
                    return ConceptTrail.Theme.Member(
                        id: qid, label: store.concept(qid)?.label ?? qid, hops: hops
                    )
                }
                return ConceptTrail.Theme(id: ancestor, label: label, depth: depth, members: members)
            }
            .sorted { $0.depth > $1.depth }
    }

    /// Shortest path between two concepts through any shared ancestor, from cached ancestry maps.
    private func graphDistance(_ a: String, _ b: String) -> Int? {
        let mapA = ancestryCached(a), mapB = ancestryCached(b)
        let (small, large) = mapA.count <= mapB.count ? (mapA, mapB) : (mapB, mapA)
        var best: Int?
        for (ancestor, hopsA) in small {
            guard let hopsB = large[ancestor] else { continue }
            let total = hopsA + hopsB
            if best == nil || total < best! { best = total }
        }
        return best
    }

    /// The deepest ancestor every member of the cluster shares.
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

    /// Ancestry walks are the expensive part of all of this; one walk per concept per block.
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

    /// Root-first ancestor labels ending at the concept itself, walking the most general parent
    /// line. Wikidata is a lattice, so this is *a* path, not *the* path — good enough to orient
    /// the author, and cached because ancestry walks are the expensive part.
    private func hierarchyChain(for qid: String) -> [String] {
        if let cached = chainCache[qid] { return cached }
        guard let store else { return [] }

        var chain: [String] = [store.concept(qid)?.label ?? qid]
        var current = qid
        for _ in 0..<4 {
            let parents = store.ancestry(of: current).filter { $0.value == 1 }.keys
            let next = parents.min { a, b in
                (store.depth(of: a) ?? Int.max, a) < (store.depth(of: b) ?? Int.max, b)
            }
            guard let next, next != current else { break }
            chain.append(store.concept(next)?.label ?? next)
            current = next
        }

        let rootFirst = Array(chain.reversed())
        chainCache[qid] = rootFirst
        return rootFirst
    }

    /// Hold-back gate: a match that ends at the author's most recent completed word does not show
    /// yet — the following word may extend it into a longer compound. "electron" must not
    /// categorize as the particle, nor "cloud" as weather, while "electron cloud" is still
    /// arriving one word at a time; the longest reading should be the first one anybody sees.
    /// Punctuation after the word releases the hold immediately (a sentence break ends the
    /// compound possibility), as does moving the caret away. Costs one word of latency on every
    /// pill, which is the price of never flashing a sub-reading — the author's own suggestion.
    private func withheld(_ matches: [ConceptMatch], in text: String, caret: Int) -> [ConceptMatch] {
        let words = ConceptTagger.words(in: text)
        // The last word fully typed before the caret: its end sits strictly before the caret
        // (something — space or the next word — was typed after it).
        guard let lastEnd = words.map(\.range.upperBound).filter({ $0 < caret }).max() else {
            return matches
        }

        // Whatever sits between that word and the caret decides whether the compound can still
        // grow: spaces and an in-flight word keep the hold; anything else (period, comma, a
        // second space after punctuation…) releases it.
        let units = Array(text.utf16)
        guard lastEnd <= units.count, caret <= units.count, lastEnd < caret else { return matches }
        let between = String(decoding: units[lastEnd..<caret], as: UTF16.self)
        let stillExtendable = between.allSatisfy {
            $0 == " " || $0.isLetter || $0.isNumber || $0 == "'" || $0 == "-"
        }
        guard stillExtendable else { return matches }

        return matches.filter { $0.range.upperBound != lastEnd }
    }

    /// Grammar gate: drop single-word matches whose word is not functioning as a noun in this
    /// sentence — "can" the modal must not tag as the container. This is sentence-local
    /// *linguistic* evidence, the kind the tagger's design explicitly allows; what stays
    /// forbidden is document-level topical context, which would erase the divergence signal.
    /// `NLTagger` runs on-device in the same layer autocorrect uses. Multi-word matches pass
    /// untouched (compounds are nominal by construction), and so does anything the classifier
    /// has no opinion on — uncertainty must not silently delete a tag.
    private func nounFiltered(_ matches: [ConceptMatch], in text: String) -> [ConceptMatch] {
        guard matches.contains(where: { $0.wordCount == 1 }) else { return matches }

        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        let suppressed: Set<NLTag> = [
            .verb, .adverb, .pronoun, .determiner, .preposition,
            .conjunction, .particle, .interjection,
        ]

        return matches.filter { match in
            guard match.wordCount == 1 else { return true }
            guard let range = Range(match.nsRange, in: text) else { return true }
            let (tag, _) = tagger.tag(at: range.lowerBound, unit: .word, scheme: .lexicalClass)
            guard let tag else { return true }
            return !suppressed.contains(tag)
        }
    }

    /// Confirmed spans read off the storage rather than kept in a map — attributes move with the
    /// text through every edit, so the storage is the one position index that is never stale.
    private func confirmedSpans(in storage: NSTextStorage) -> [Range<Int>: (qid: String, kind: EntityKind)] {
        var spans: [Range<Int>: (qid: String, kind: EntityKind)] = [:]
        let full = NSRange(location: 0, length: storage.length)
        guard full.length > 0 else { return spans }

        storage.enumerateAttribute(.entityType, in: full) { value, range, _ in
            guard let raw = value as? String,
                  let kind = EntityKind(rawValue: raw),
                  kind == .concept || kind == .location,
                  let payload = storage.attribute(.entityPayload, at: range.location, effectiveRange: nil) as? String,
                  let data = payload.data(using: .utf8),
                  let json = try? JSONDecoder().decode(JSONValue.self, from: data),
                  case .string(let qid) = json
            else { return }
            spans[range.location ..< NSMaxRange(range)] = (qid, kind)
        }
        return spans
    }

    // MARK: - Platform seams

    private var plainText: String {
        #if canImport(UIKit)
        textView?.text ?? ""
        #elseif canImport(AppKit)
        textView?.string ?? ""
        #endif
    }

    private var storage: NSTextStorage? {
        #if canImport(UIKit)
        textView?.textStorage
        #elseif canImport(AppKit)
        textView?.textStorage
        #endif
    }

    private var caret: Int {
        #if canImport(UIKit)
        textView?.selectedRange.location ?? 0
        #elseif canImport(AppKit)
        textView?.selectedRange().location ?? 0
        #endif
    }
}

// MARK: - Popover

/// The card shown when a pin is tapped: confirm a provisional reading, choose between contested
/// senses, or retract a confirmed tag.
struct ConceptTagPopover: View {
    let selection: ConceptTagSelection
    @ObservedObject var tagging: BlockConceptTagging

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch selection.decoration.state {
            case .contested:
                Text("Which did you mean?")
                    .font(.subheadline.weight(.semibold))
                ForEach(selection.choices) { choice in
                    Button {
                        tagging.confirm(qid: choice.qid, for: selection.decoration)
                    } label: {
                        choiceLabel(choice)
                    }
                    .buttonStyle(.plain)
                }

            case .provisional:
                if let choice = selection.choices.first {
                    choiceLabel(choice)
                    Button("Confirm tag") {
                        tagging.confirm(qid: choice.qid, for: selection.decoration)
                    }
                    .buttonStyle(.borderedProminent)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

            case .confirmed:
                if let choice = selection.choices.first {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .foregroundStyle(.tint)
                        choiceLabel(choice)
                    }
                    Button("Remove tag", role: .destructive) {
                        tagging.removeTag(for: selection.decoration)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
        }
        .padding(14)
        .frame(minWidth: 240, maxWidth: 320)
        #if canImport(UIKit)
        .presentationCompactAdaptation(.popover)
        #endif
    }

    private func choiceLabel(_ choice: ConceptChoice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(choice.label)
            if let detail = choice.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
