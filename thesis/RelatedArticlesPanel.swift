//
//  RelatedArticlesPanel.swift
//  thesis
//
//  The right sidebar's stage: articles the corpus holds near what is being written, keyed by
//  the same primary concept the left panel names. Fed by `WritingHorizonEngine` through
//  `ConceptTrail`; served by `ConceptContextService.related(to:)`.
//

import SwiftUI

#if os(macOS)
import AppKit

/// Same isolation as the left panel: its own hosting view with `sizingOptions = []`, so this
/// sidebar's updates can never reach the window's layout engine. See ConceptPanelHost for the
/// five-crash history behind this.
struct RelatedArticlesPanelHost: NSViewRepresentable {
    func makeNSView(context: Context) -> NSHostingView<RelatedArticlesPanel> {
        let host = NSHostingView(rootView: RelatedArticlesPanel())
        host.sizingOptions = []
        return host
    }

    func updateNSView(_ nsView: NSHostingView<RelatedArticlesPanel>, context: Context) {}
}
#endif

struct RelatedArticlesPanel: View {
    @ObservedObject private var trail = ConceptTrail.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc")
                    .foregroundStyle(.yellow)
                Text("Related")
                    .font(.headline)
                Spacer()
                if let primary = trail.primary {
                    Text(primary.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch trail.relatedStatus {
                    case .idle:
                        Text("Pause after writing and articles near the discussion appear here.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    case .loading:
                        Text("asking the corpus…")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    case .unavailable:
                        Text("corpus unavailable")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    case .notInstalled:
                        // The layout this pane will have is settled now, with the slot empty and
                        // saying so. Nothing is redesigned when the index lands — the rows arrive
                        // in a column that already exists.
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No research index installed.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Concepts are being read on this device. Papers appear here once an index is downloaded.")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    case .empty:
                        Text("Nothing near this yet.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    case .loaded:
                        ForEach(trail.related) { article in
                            RelatedArticleRow(article: article)
                        }
                    }
                }
                .padding(12)
            }
        }
    }
}

private struct RelatedArticleRow: View {

    let article: RelatedArticle

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(article.title)
                .font(.callout.weight(.semibold))
                .lineLimit(2)
            if let summary = article.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
            HStack(spacing: 4) {
                if let source = article.source {
                    Text(source)
                }
                if let url = article.url, let link = URL(string: url) {
                    Link("open", destination: link)
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
    }
}
