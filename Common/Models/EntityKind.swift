//
//  EntityKind.swift
//  451Clients
//
//  The semantic kind of a typed text range — the vocabulary for tagging a span of a 451 document.
//
//  Lived in `thesis/RichAttributes.swift`, which made it look like editor code and left the rest of
//  the platform able to *read* `TextRun.attrs.entityType` without being able to name what it found.
//  That was tolerable while every kind was a thesis authoring concern; `.slide` is not — a latent
//  presentation is a property of every 451 document, so its vocabulary has to sit beside the schema
//  that carries it. See `thesis/Documentation/PRESENTATION_PROJECTION.md`.
//
//  What stayed in thesis: the `NSAttributedString.Key`s (`app.entityType` / `app.entityPayload`)
//  and the codec that bridges them. Same seam as `RichDoc` vs `RichTextCodec` — naming a tag is
//  shared, carrying one through an editor is not.
//

import Foundation

/// The semantic kind of a typed text range.
///
/// Persisted as the raw string in `TextRun.attrs.entityType`, **not** as this enum, so a document
/// written by a client that knows a kind this build does not decodes as a plain string rather than
/// failing. Adding a case here is therefore safe for documents already written; the raw value
/// becomes permanent once a document carrying it leaves the machine.
///
/// See `VARIABLE_OBJECT_KIND.md` for the variable carrier and
/// `PRESENTATION_PROJECTION.md` for the slide one.
public enum EntityKind: String, Codable, CaseIterable {
    /// A Wikidata-backed idea; payload is a qid.
    case concept
    /// A place. Indexed as a concept until the server grows a distinct kind for it.
    case location
    /// A fill-in slot; payload is a `VariableManifest`.
    case variable
    /// A span of prose bound to a graphic, forming one slide of the document's latent
    /// presentation. Payload is a `SlideManifest`. Unlike the others this is not an index-3
    /// entity — it describes how the document presents itself, not something to search for.
    case slide
}
