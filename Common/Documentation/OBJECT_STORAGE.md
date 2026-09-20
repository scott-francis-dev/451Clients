# Where an object lives — internal or external

**Status:** rule decided. Mechanics open. New notes start in `Common/Documentation/`;
`PRESENTATION_PROJECTION.md` and `VARIABLE_OBJECT_KIND.md` move here when something else is
touching those paths.

A 451 document is text plus objects. Some of those objects sit *in* the document and some sit
beside it, and until now which one an object got was decided kind by kind — charts inside, images
outside — rather than by any rule. A four-dimensional data set is the case that makes the absence
of a rule expensive, because it is obviously too big to embed and obviously a legitimate thing to
put in a paper.

## The rule

> **Data the author edits in place is internal. Data that arrives from somewhere else is
> external.** Size is a backstop, not the test.

Not "small things inside, big things outside", because size is a consequence rather than a cause,
and the cases it gets wrong are the interesting ones. An equation is three characters and internal
because the author types it. A 40-row table the author keys in is internal for the same reason,
even though a 40-row export of someone else's measurements is not. What decides it is whether
editing the object means editing *the document*.

The size backstop stays because the rule can be satisfied pathologically — somebody pastes a
million rows by hand — and because an embedded object is rewritten in full on every keystroke that
touches the document, which stops being free once the document is hashed and signed.

## The two doors already exist

`ObjectRun` has one field for each:

```swift
public var state: [String: JSONValue]?  // internal — structured JSON, carried in the document
public var assetRef: String?            // external — "for images or external assets"
```

| object | door | why |
|---|---|---|
| equation | `state` — the expression | typed by the author |
| chart | `state` — `SerializedChartState`, every series and point | edited in place |
| sketch | `state` — `drawingData` | drawn by the author |
| slide manifest | `state` — see `PRESENTATION_PROJECTION.md` | describes a relationship between parts of *this* document; meaningless outside it |
| image | `assetRef` | arrives as a file |
| large data set | `assetRef` | arrives from an instrument, an export, a colleague |

The rule does not reclassify anything currently shipping. It explains what is already there, which
is the point — a rule that reorganises the existing cases is usually a rule about the wrong thing.

## The external side already has a prototype

`ChunkLoader`, `DataSource` and `RowIndex` in `thesis/` read *byte-range windows* out of a backing
source — "local file today, S3 tomorrow" — rather than loading a table into memory. That is the
shape a large data set needs, and it exists. What it lacks is a way for the document to say which
source it means.

## What `assetRef` has to become

Today it is a bare `String`, and jtgs writes `"jordan_rift"` into it — a *name*. A name cannot do
either job a reference has to do:

1. **Resolve** — which file, in which folder, of the package this document belongs to.
2. **Verify** — what those bytes should hash to.

The second is not optional here, and the platform already knows it. `Server451Attestation` folds
every media item's hash into the string the author signs, and says why:

> unsigned hashes would let the files be swapped while the record still verified

So an attested document's external files *are* covered — by the attestation record. The document
itself still has no idea which bytes it meant. Any package format lands on this field.

Sketch, not a decision:

```swift
struct AssetRef: Codable, Equatable {
    var path: String       // relative to the document package
    var sha256: String?    // nil while still being authored; required to publish
    var mediaType: String?
    var bytes: Int?
}
```

`sha256` is the whole point and also the awkward part: it cannot be filled while the author is
still changing the file, so it has to be nil-able during authoring and mandatory at publish — a
validation rule rather than a type guarantee.

## The package, and the spine

The eventual shape is a folder — an S3 container holding the text, the images, the data sets —
which makes a 451 document a package rather than a file, the way an `.epub` or an `.rtfd` is.

Part of that already exists: **`Document451.pages` is the spine.** An ordered array of parts, each
carrying its own `richTextJSON`. What is missing is everything around it — a manifest of the
non-text objects, and the relative paths that `assetRef` would resolve against.

Worth noting the tension before anyone builds it. A partitioned spine is what lets a reader stream
one part at a time, which is why `ChunkLoader` exists. But `pages` being a hard partition is also
what makes a *movable* page break expensive: moving one means re-partitioning text between two
stored objects rather than moving a marker. See the page section of `PRESENTATION_PROJECTION.md`;
the likely resolution is that the authored form is a flow with marks and the stored form is
partitioned at those marks, but that is not decided.

## Open questions

1. **The size backstop's number.** Unset, and it should be a soft warning rather than a refusal —
   refusing to embed at a threshold produces a document that will not save.
2. **Promotion.** An object that starts internal and outgrows it — a pasted table that becomes a
   real data set. Is that an author action, an offer, or automatic? Automatic promotion silently
   changes a document from a file into a package.
3. **Demotion.** Probably never: an external object that becomes internal would inline bytes the
   author never chose to carry, and would break any hash already signed over the package.
4. **Who writes the package.** The client has the bytes and the folder layout; the server has the
   attestation. Neither currently owns "assemble the package", and the submit/attest split in
   `STATUS_2026-09-11.md` §1 means the answer differs by route.
