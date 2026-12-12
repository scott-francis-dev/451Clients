//
//  ConceptHierarchyPanel.swift
//  thesis
//
//  The persistent answer to "what did the tagger just read?" — the pills fade in three seconds,
//  this panel holds the trail. Lives in the editor's left sidebar in place of the AI assistant.
//

import Combine
import SwiftUI

/// The tagged concepts of the active block, published by `BlockConceptTagging` as the author
/// types. One shared instance: exactly one block is being edited at a time, and the panel shows
/// the writer's current context, not an archive.
@MainActor
final class ConceptTrail: ObservableObject {

    static let shared = ConceptTrail()

    struct Entry: Identifiable, Equatable {
        let id: String
        /// The text as typed.
        let surface: String
        /// Ancestor labels, most general first, ending at the concept itself. Empty for a
        /// contested word — drawing one hierarchy for an unresolved fork would assert an answer
        /// the author has not given.
        let chain: [String]
        /// For contested entries: the fork ("deity or savant?"). For resolved ones: the reading's
        /// label when it differs from the typed word.
        let detail: String?
        let state: ConceptDecoration.State
    }

    /// Where the block's concepts converge: a cluster of related concepts, headed by the deepest
    /// ancestor they all share. "Vatican, Rome, Catholic Church" should not read as three
    /// unrelated chains — this is the panel's answer to what the paragraph is about.
    struct Theme: Identifiable, Equatable {
        let id: String
        /// The shared ancestor's label.
        let label: String
        /// How specific the shared ancestor is — deeper is a stronger statement of aboutness.
        let depth: Int
        let members: [Member]

        struct Member: Identifiable, Equatable {
            let id: String
            let label: String
            /// Steps from the member up to the shared ancestor.
            let hops: Int
        }
    }

    /// The best orthogonal lift — what the author is addressing right now, nominated by
    /// `WritingHorizonEngine` from the recency window scored against section and document.
    struct Primary: Equatable {
        let qid: String
        let label: String
        /// Root-first ancestor labels ending at the concept.
        let chain: [String]
        let posture: Posture
        /// Labels of the recency concepts that elected this theme.
        let members: [String]

        /// Whether the author is deepening established territory or introducing a new thread —
        /// the introduction is the moment worth assisting, not an anomaly to suppress.
        enum Posture {
            case deepening
            case introducing
        }
    }

    enum ContextStatus {
        case idle, loading, loaded, empty, unavailable
        /// No research index is installed on this device, and the corpus service did not answer
        /// either. Distinct from `.unavailable` (something to ask, which failed) and from
        /// `.empty` (something answered, with nothing) because those three ask the reader to do
        /// three different things — wait, retry, or install. Same reasoning as
        /// `BlockConceptTagging`'s "TAGGING OFF" message: a missing substrate is a state to
        /// admit, not an empty list to render.
        case notInstalled
    }

    /// The server-call truth light: steady blue marks the spot where the corpus gets called,
    /// bright while a call is in flight, red for a second when one fails. Exists so the server
    /// leg is visible even when — especially when — there is no server to answer.
    enum ServerBlip {
        case idle, calling, failed
    }

    @Published fileprivate(set) var entries: [Entry] = []
    @Published fileprivate(set) var themes: [Theme] = []
    @Published fileprivate(set) var primary: Primary?
    @Published fileprivate(set) var context: [ConceptContextItem] = []
    @Published fileprivate(set) var contextStatus: ContextStatus = .idle
    @Published fileprivate(set) var serverBlip: ServerBlip = .idle
    /// Articles near the current discussion, for the right sidebar.
    @Published fileprivate(set) var related: [RelatedArticle] = []
    @Published fileprivate(set) var relatedStatus: ContextStatus = .idle

    private var blipRevert: Task<Void, Never>?

    func update(_ entries: [Entry], themes: [Theme]) {
        // Deferred a runloop turn, never synchronous: callers sit inside the text view's
        // change/layout callbacks, and a synchronous @Published mutation makes SwiftUI dirty the
        // sidebar's scroll view during AppKit's display-cycle layout pass — which AppKit treats
        // as an NSInternalInconsistencyException and aborts (the 2026-09-24 crash reports, both
        // at `-[NSWindow _postWindowNeedsLayout]`).
        // Equality-gated as well as deferred: republishing identical state still makes SwiftUI
        // re-measure the sidebar, and enough no-op re-measures inside one window-resize cascade
        // trips AppKit's layout-loop breaker (NSGenericException, "more Layout Window passes
        // than there are views" — the 2026-09-26 crash).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.entries != entries { self.entries = entries }
            if self.themes != themes { self.themes = themes }
        }
    }

    func setPrimary(_ primary: Primary?) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.primary != primary else { return }
            self.primary = primary
        }
    }

    func setContext(_ items: [ConceptContextItem], status: ContextStatus) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.context != items || self.contextStatus != status else { return }
            self.context = items
            self.contextStatus = status
        }
    }

    func setRelated(_ items: [RelatedArticle], status: ContextStatus) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.related != items || self.relatedStatus != status else { return }
            self.related = items
            self.relatedStatus = status
        }
    }

    /// A server call just left the building.
    func noteServerCall() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.blipRevert?.cancel()
            if self.serverBlip != .calling { self.serverBlip = .calling }
        }
    }

    /// …and came back. Failure shows red for one second, then the steady blue returns.
    func noteServerResult(success: Bool) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.blipRevert?.cancel()
            if success {
                if self.serverBlip != .idle { self.serverBlip = .idle }
                return
            }
            self.serverBlip = .failed
            self.blipRevert = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.serverBlip == .failed else { return }
                self.serverBlip = .idle
            }
        }
    }
}

#if os(macOS)
import AppKit

/// The panel in its own hosting view with `sizingOptions = []` — AppKit's mechanism for
/// "this SwiftUI subtree never reports size changes upward." Five layout-loop crashes
/// (2026-09-24 → 10-03) all ran through the window reacting to this sidebar's size reports;
/// this severs that channel at the AppKit boundary rather than hoping SwiftUI stays quiet.
/// The panel draws and scrolls normally inside its fixed frame.
struct ConceptPanelHost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSHostingView<ConceptHierarchyPanel> {
        let host = NSHostingView(rootView: ConceptHierarchyPanel())
        host.sizingOptions = []
        return host
    }

    func updateNSView(_ nsView: NSHostingView<ConceptHierarchyPanel>, context: Context) {}
}
#endif

/// Left-sidebar panel listing the active block's concepts, each in its hierarchy.
struct ConceptHierarchyPanel: View {
    @ObservedObject private var trail = ConceptTrail.shared

    private var fillColor: Color {
        switch trail.serverBlip {
        case .idle: return .clear
        case .calling: return .blue
        case .failed: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                    .foregroundStyle(.yellow)
                Text("Concepts")
                    .font(.headline)
                Spacer()
                // The server-call site, made visible. Fixed size, color-only changes — this
                // sidebar has a history with layout feedback loops and keeps its footprint still.
                // Hollow ring = ready, filled blue = call in flight, filled red = call failed.
                // Hollow-vs-filled is readable at a glance where bright-vs-dim blue was not.
                HStack(spacing: 4) {
                    Circle()
                        .strokeBorder(Color.blue, lineWidth: 1.5)
                        .frame(width: 10, height: 10)
                        .overlay(
                            Circle()
                                .fill(fillColor)
                                .padding(trail.serverBlip == .idle ? 5 : 0)
                        )
                    Text("corpus")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .help("Corpus call site — ring: ready, filled blue: calling, red: call failed")
                if !trail.entries.isEmpty {
                    Text("\(trail.entries.count)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)

            Divider()

            if trail.entries.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No concepts yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("As you type, recognized words appear here in their hierarchy.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(12)
                Spacer()
            } else {
                ScrollView {
                    // Plain VStack, deliberately: the trail holds at most a dozen rows, and a
                    // lazy container's load-as-needed re-measurement is extra layout traffic in
                    // the exact path the window-layout loop breaker watches.
                    VStack(alignment: .leading, spacing: 16) {
                        if let primary = trail.primary {
                            PrimaryConceptHeader(primary: primary)
                            ContextSection(status: trail.contextStatus, items: trail.context)
                            Divider()
                        }
                        if !trail.themes.isEmpty {
                            VStack(alignment: .leading, spacing: 12) {
                                Text("Converges on")
                                    .font(.caption.smallCaps())
                                    .foregroundStyle(.secondary)
                                ForEach(trail.themes) { theme in
                                    ConceptThemeRow(theme: theme)
                                }
                            }
                            Divider()
                        }
                        ForEach(trail.entries) { entry in
                            ConceptHierarchyRow(entry: entry)
                        }
                    }
                    .padding(12)
                }
            }
        }
    }
}

private struct PrimaryConceptHeader: View {

    let primary: ConceptTrail.Primary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Primary concept")
                    .font(.caption.smallCaps())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(primary.posture == .deepening ? "deepening" : "new thread")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(
                        primary.posture == .deepening
                            ? Color.secondary.opacity(0.15)
                            : Color.yellow
                    ))
                    .foregroundStyle(primary.posture == .deepening ? Color.secondary : Color.black)
            }
            Text(primary.label)
                .font(.title3.weight(.semibold))
            if primary.chain.count > 1 {
                Text(primary.chain.dropLast().joined(separator: " ▸ "))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if !primary.members.isEmpty {
                Text(primary.members.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ContextSection: View {

    let status: ConceptTrail.ContextStatus
    let items: [ConceptContextItem]

    var body: some View {
        switch status {
        case .idle, .empty:
            EmptyView()
        case .loading:
            // Deliberately no spinner: an animating view in this sidebar keeps CA transactions
            // flowing through the same window-layout path the loop breaker watches.
            Text("asking the corpus…")
                .font(.caption)
                .foregroundStyle(.tertiary)
        case .unavailable:
            Text("corpus unavailable")
                .font(.caption)
                .foregroundStyle(.tertiary)
        case .notInstalled:
            Text("no research index installed")
                .font(.caption)
                .foregroundStyle(.tertiary)
        case .loaded:
            VStack(alignment: .leading, spacing: 10) {
                Text("From the corpus")
                    .font(.caption.smallCaps())
                    .foregroundStyle(.secondary)
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Image(systemName: item.kind == .citation ? "quote.opening" : "doc.text")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            Text(item.title)
                                .font(.caption.weight(.semibold))
                                .lineLimit(2)
                        }
                        if let summary = item.summary, !summary.isEmpty {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }
                        HStack(spacing: 4) {
                            if let source = item.source { Text(source) }
                            if let count = item.citedByCount { Text("· cited by \(count)") }
                        }
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }
}

private struct ConceptThemeRow: View {

    let theme: ConceptTrail.Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.caption)
                    .foregroundStyle(.yellow)
                Text(theme.label)
                    .font(.callout.weight(.semibold))
            }
            ForEach(theme.members) { member in
                HStack(spacing: 4) {
                    Image(systemName: "arrow.turn.down.right")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                    Text(member.label)
                        .font(.caption)
                    Text(member.hops == 1 ? "1 step" : "\(member.hops) steps")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.leading, 14)
            }
        }
    }
}

private struct ConceptHierarchyRow: View {

    let entry: ConceptTrail.Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if case .contested(let alternatives) = entry.state {
                // No hierarchy to draw until the author picks a sense; show the fork itself.
                HStack(spacing: 6) {
                    Text(entry.surface)
                        .font(.callout.weight(.semibold))
                    Text("\(alternatives)")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Circle().fill(.yellow))
                        .foregroundStyle(.black)
                }
                if let detail = entry.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else {
                // Ancestors above, the typed word at the leaf — root-first, indented per level.
                ForEach(Array(entry.chain.dropLast().enumerated()), id: \.offset) { level, label in
                    HStack(spacing: 4) {
                        if level > 0 {
                            Image(systemName: "arrow.turn.down.right")
                                .font(.system(size: 8))
                                .foregroundStyle(.tertiary)
                        }
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, CGFloat(level) * 12)
                }

                HStack(spacing: 6) {
                    if entry.chain.count > 1 {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                    Text(entry.surface)
                        .font(.callout.weight(.semibold))
                        .underline(true, color: .yellow)
                    if entry.state == .confirmed {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.yellow)
                    }
                }
                .padding(.leading, CGFloat(max(0, entry.chain.count - 1)) * 12)

                // The reading's own name, when it says more than the typed word did.
                if let detail = entry.detail,
                   detail.localizedCaseInsensitiveCompare(entry.surface) != .orderedSame {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, CGFloat(max(0, entry.chain.count - 1)) * 12)
                }
            }
        }
    }
}
