//
//  BlockConceptTagging.swift
//  thesis
//
//  Drives LiveConceptTagger for one text block while it is edited, and owns the confirm flow.
//

import Combine
import Foundation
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

    /// The bundled pack, opened once for the whole app. Nil means this build ships without one
    /// and tagging is off — every entry point below checks and does nothing.
    private static let sharedStore: SQLiteConceptStore? = {
        let store = SQLiteConceptStore.bundled()
        if store == nil {
            let url = SQLiteConceptStore.bundledPackURL()
            ConceptTagLog.log(url == nil
                ? "TAGGING OFF — no concept pack in the app bundle."
                : "TAGGING OFF — pack found (\(url!.lastPathComponent)) but failed to open.")
        } else {
            ConceptTagLog.log("Concept pack opened — tagging is on.")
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

    private func refreshDecorations(flash: [Range<Int>]) {
        guard let store, let live, let storage else { return }

        let confirmed = confirmedSpans(in: storage)
        var decorations = store.decorations(for: live.currentMatches, confirmed: confirmed.mapValues(\.qid))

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
        pins?.setDecorations(
            decorations.sorted { $0.range.lowerBound < $1.range.lowerBound },
            flash: flash
        )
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
