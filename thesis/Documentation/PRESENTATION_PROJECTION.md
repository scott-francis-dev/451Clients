# The latent presentation — scoping

**Status:** design. Three decisions made — the carrier is a span (§2), the manifest lives on an
anchor `ObjectRun` rather than duplicated across the prose (§2), and `EntityKind` moved to
`Common/` with `case slide` (built). The rest is proposed; §6 lists what is genuinely open.
Companion to `VARIABLE_OBJECT_KIND.md`, and it reuses that document's carrier pattern wholesale —
read it first.

Every 451 document already contains its own presentation. A paper has figures sitting in the
paragraphs that discuss them; jtgs has maps and lists bound to stretches of narration. The deck is
not something you *export from* the document, it is a **projection of** it — Keynote built in,
running on the paper you already wrote.

The consequence worth stating up front: **there is no second artifact.** Nothing to keep in sync,
nothing to regenerate, nothing that goes stale when the paper is edited. If the deck ever becomes a
file of its own, this design has failed.

---

## 1. A paper and a Bible study are the same shape

| | how the visual binds to the prose |
|---|---|
| jtgs | **explicit** — the author wrote `[MAP: jordan_rift]` over a stretch of narration |
| a paper | **implicit** — the chart sits in the paragraph that explains it |

jtgs is the case where the author did the binding by hand. That is the whole difference, and it
says exactly what the authoring assistant is *for*: converting implicit into explicit. It is not
decoration on the feature, it is the only genuinely hard step.

So: **a slide is a span of prose plus a graphic.**

---

## 2. The carrier is a span, and that is not a new idea here

`VARIABLE_OBJECT_KIND.md` already settled this shape for variables, and its reasoning transfers
without modification:

> **Why a range, not an `ObjectRun`:** a variable is real, readable, editable, fillable text.
> Filling changes the run's **text**; the `entityType` + manifest **stay on the run**.

A slide is the same: the prose is real, readable, editable text that the author owns and rewrites
at will. Model-drafted text is *text* — it lands in the document and is edited like anything else.
Nothing about it is a separate class of content. The attribute rides the span; the words underneath
are the author's to change.

This is why RTF and `NSAttributedString` were the right substrate. The span *is* the binding, and
`NSAttributedString` maintains it through editing for free — insertions extend it, deletions shrink
it, splits split it. No index to recompute.

```swift
// Common/Models/EntityKind.swift — done
public enum EntityKind: String, Codable, CaseIterable { case concept, location, variable, slide }
```

### The manifest lives on the graphic; the prose carries only an id

The obvious reading of "attribute on a span" puts the whole manifest in `entityPayload`. That is
wrong here, and the reason is worth writing down because it is the one place slides differ from
variables.

`Attributes` hangs off a `TextRun`. A variable is usually one run — a name, a date — so one copy of
its manifest. A slide spans paragraphs, and a paragraph is a `Block`, so the payload is repeated on
every run in the span:

```json
"p1" → entityPayload {"slideID":"s-3","graphic":"jordan_rift","include":true}
"p2" → entityPayload {"slideID":"s-3","graphic":"jordan_rift","include":true}   ← again
```

Three, ten, thirty identical copies, and nothing structurally preventing two of them disagreeing.

So the manifest gets exactly one home — **an anchor `ObjectRun`**, which is a single node by
construction and already carries a free-form `state`. The prose runs carry only the grouping key:

```swift
// on every text run of the slide — grouping only
attrs.entityType   = "slide"
attrs.entityPayload = { "slideID": "s-3" }

// once, on the anchor ObjectRun
state = SlideManifest(...)
```

```swift
// Layer 1 — shared, app-agnostic, lives beside Document451 in Common/Models/
struct SlideManifest: Codable, Equatable {
    var slideID: String   // ties the anchor to its prose
    var title: String?
    var ordinal: Int?     // presentation-order override; nil = document order
    var include: Bool     // the author's decision, and the only thing the deck really needs
    var build: Bool       // same base, one more layer (jtgs `MAP+`)
    var boundBy: Origin?  // .author | .accepted — see §5
}
```

A bare `{"slideID": "s-3"}` still repeats per run, but an id cannot *disagree* in any meaningful
way: it either matches the anchor or it starts a different slide.

**`GraphicRef` is gone, and that is the real prize.** The anchor *is* the graphic — its `kind`,
its `assetRef`, its own `state` already say what to draw. A reference type existed only to point at
a graphic from somewhere else, and there is no somewhere else any more.

### Every slide has an anchor, including the ones with nothing to draw

A text-only slide — a section title, or jtgs's `[SPEAKER]` — has no figure. Rather than making the
manifest homeless and falling back to duplication, such a slide still gets an anchor: an
`ObjectRun` that renders nothing. One shape, always, and the presence of an anchor is what makes
something a slide at all.

### Anchor and prose are linked by id, not by containment

The anchor does not have to sit inside the span. A figure on page three discussed on page four is
one slide, joined by `slideID`. Containment would have been simpler and would have forbidden the
most ordinary thing in a paper.

### Seeing the span: the boundary pin

A span you cannot see is a span you edit by accident, which is what made "what happens when you
type at the edge" a real problem rather than a pedantic one. The answer is to stop hiding it: a
small **pin** marks each edge of a slide's prose, the way a map pin marks a place.

**Two pins, not one.** The tempting economy is to treat the figure as the start marker and only pin
the end. It does not hold — the anchor links by id, so the figure may not be adjacent to the prose
at all, and a slide with nothing to draw has no visible figure to start from. The span's two edges
are genuinely independent of where the anchor sits, so both get pinned.

**A pin is a decoration, not a character.** This is the part to get right. The pin is *rendered
from* the attribute, not stored in the text:

- nothing is added to the document, so word counts, export and hashing are untouched
- it cannot be deleted by a stray backspace, which would otherwise leave a span with one edge
- it needs no round-trip through `RichTextCodec`, because there is nothing to round-trip

Dragging a pin is therefore not moving an object — it is **re-applying the attribute over a
different range**. The document changes; the pin was never in it. Mechanically: hit-test the pin in
an overlay above the text view, map the drag point back to a character index, re-tag.

Note the asymmetry with the anchor, which *is* a real node in the document. Anchor: stored. Pins:
drawn. Easy to conflate, and expensive to conflate.

**Phasing.** Drawing the pins is what removes the surprise, and it is worth having on its own
before dragging exists: an author who can see where a slide ends will not absorb the next paragraph
into it by accident. Dragging is the refinement, not the fix.

### The other boundary: what ends a page

Nothing does. Checked: a `Page` is only ever constructed by an explicit add-a-page action
(`DraftEditorView`, `DraftsStore`), titled `"Page \(count + 1)"`. No rule ends one, because no rule
was ever written.

That absence is an opportunity, because the page thesis wants is not the page a word processor
means. A word-processor page ends after twenty-eight lines — a *physical* measure, an artifact of
paper. The page here is **semantic: the amount of material in which one topic can be explored**,
decided by the author. It is what people already do by hand when an introduction runs a third of a
page and they break anyway, because the thought is finished and the next one is different.

So the two boundaries are the same kind of object at two scales:

```
┌─ page ─ "The geography matters" ─────────────────────────┐
│  ┌─ slide ── the rift map ──────────────────────────┐    │
│  │  prose bound to that figure                      │    │
│  └──────────────────────────────────────────────────┘    │
│  ┌─ slide ── the trade routes ──────────────────────┐    │
│  │  prose bound to that one                         │    │
│  └──────────────────────────────────────────────────┘    │
└──────────────────────────────────────────────────────────┘
```

**Invariant: at least one slide per page, often more.** A page that presents as nothing is a page
the deck skips, which means the document and its presentation have quietly diverged — the thing
this whole design exists to prevent. A page with no figure still satisfies it: its slide is an
anchor with nothing to draw, which is already a case we have.

### Suggested, then owned

Both boundaries want the same treatment, and it is the treatment already proposed for the
authoring prompt in §4: the system offers, the author decides, and after that the author's decision
stands.

| state | stored? | recomputed? |
|---|---|---|
| **provisional** — the system's guess at where a topic or a slide ends | no, drawn only | freely, as the text changes |
| **committed** — the author accepted it, or moved it | yes | never |

This falls out of the pin-is-a-decoration rule rather than being a second mechanism: a provisional
boundary is *only* a decoration, and committing one is what writes something to the document.

The constraint that matters: a committed boundary must never move on its own. A document whose
structure reflows semantically while you type is unusable, and worse, unreviewable — you cannot
sign something that rearranges itself.

### What the suggestion is made of — concept drift

A page ends where the topic changes, so the signal is the concept vector already being extracted
for other purposes. **A boundary is where the concepts stop matching.** Nothing new has to be
invented or trained; this is the same evidence already used for finding similar content and for
measuring divergence in authorship, asked a different question.

The comparison function is written and on-device:

```swift
// thesis/ConceptProfile.swift — already used for search re-ranking
public func affinity(for concepts: [String]) -> Double
```

Slide a window through the text, score each window's concepts against the preceding one, and the
troughs are the candidate boundaries. One mechanism serving three purposes rather than a fourth
subsystem, and — importantly — it fails cheaply: a provisional boundary is *drawn, not stored*, so
a bad guess costs a glance rather than a corrupted document.

**Where the concepts come from matters, and the two sources are not interchangeable:**

- **In the document** — `EntityKind.concept` spans, each carrying a qid. Already positional, local,
  no round trip, and they move with edits. This is the right source for live suggestion while
  someone is writing.
- **On the server** — `DocumentConcept` (`document_id`, `qid`, `concept_label`, `confidence`,
  `location`, `concept_type`) plus `citation_edges`, whose primary key already includes
  `citing_page`. The right source for anything cross-document.

⚠️ **The positional half is declared but not populated.** `DocumentConcept` has a `location` field
and `citation_edges` has `citing_page`, but the only construction site writes nothing but
`document_id` and `concept_label` — no qid, no location, no confidence. So today the server holds a
per-document *bag* of concepts, not a positioned sequence, and a bag cannot tell you where a topic
changed. Boundary detection needs the position filled in, or it needs to run entirely off the
document-side spans.

**Correction: "drift" is too coarse.** The concepts also stop matching when the writer merely goes
*deeper*, and descending into detail is the one place a page must not break. The signal is
specifically the **sawtooth reset** — coming back up the `P279` hierarchy and descending into a
different sub-branch — which is an argument finishing rather than an argument developing.

That distinction, along with why lateral divergence is a *different* signal serving a different
purpose, is written up in `Common/Documentation/CONCEPT_TOPOLOGY.md`. It also records the free
validation this gives: the expected number of resets is a genre fingerprint (twenty to forty in a
legal brief, about four in an academic paper), so detecting forty boundaries in a paper indicts the
detector rather than the paper.

**And a consequence worth having here.** Depth measures the complexity level the prose is operating
at, which makes it a *presentation control*: the same document renders at level ≤ 4 for an overview
talk and level 6 for a seminar, with no extra authoring. The deck gets its hierarchy from the
number that already drives the page break.

### The cost of moving a page break, and where it lands

Slide boundaries are cheap to move because the prose carries only a `slideID`; re-tagging a range
rewrites a handful of attributes.

Page breaks are not, as things stand. `Document451.pages` is a **hard partition** — each page is
its own object with its own `richTextJSON` — so moving a break means moving text between two
stored objects rather than moving a marker. The partition is not gratuitous: it is what lets a
reader stream one part at a time, which is why `ChunkLoader` exists.

The likely resolution, not decided: **author in a flow with marks, store partitioned at those
marks.** Editing moves a marker; saving cuts at it. That keeps both properties instead of trading
one for the other, at the cost of the two forms having to agree — which is exactly the kind of
disagreement `RichTextCodecRoundTripTests` was written to catch, so at least the pattern for
keeping it honest exists.

See `Common/Documentation/OBJECT_STORAGE.md` for the spine and package side of this.

---

## 3. The consequence for jtgs: word offsets stop being truth

The generated `jtgs.451.json` currently bakes `wordStart` / `wordEnd` into every cue. That is a
**parallel index into the text**, and it is correct only until someone edits a word — which is
precisely what opening the script in thesis invites them to do. Nothing recomputes it; it just
quietly stops describing the document.

Under the span model the binding is the span, and the offsets become **derived at export**, the way
`estSeconds` already is. Edit a paragraph in thesis, export again, the numbers are right because
they were counted rather than remembered.

This is the argument that makes spans necessary rather than merely tidier. Forced alignment still
consumes offsets — it just stops being the thing that stores them.

### What changes in the jtgs document — less than expected

jtgs already built the anchor pattern without calling it that. Every cue is an `ObjectRun` sitting
immediately before the narration it governs, carrying its own `state`. That *is* the anchor, and
`[SPEAKER]` — a cue with no asset, nothing drawn, the talking head left on screen — is already the
anchor-with-nothing-to-draw case. The design above was arrived at from the paper side and landed on
what the script side had done by hand, which is the strongest evidence available that it is right.

| today | under this design |
|---|---|
| `ObjectRun(kind: .custom, state: {role: "cue", …})` | unchanged in shape — it *is* the anchor; `state` becomes a `SlideManifest` |
| `state.cue = "map"`, `assetRef = "jordan_rift"` | unchanged — the anchor's own kind and `assetRef` say what to draw |
| `[SPEAKER]` — a cue with no asset | the anchor that renders nothing |
| narration in untagged paragraphs | gains `entityType: "slide"` + `{"slideID": …}`, binding it to its anchor |
| blocks tagged `jtgs.slide` | unchanged — these are the *graphic's* on-screen text for the self-drawing kinds, and they stay editable blocks |
| `wordStart` / `wordEnd` stored | derived at export |

So the migration is: keep the objects, retag the narration, stop storing offsets. The `jtgs.*`
prefix goes away with the promotion — this stops being one app's private vocabulary.

> **Naming.** `cue` is wrong for this object and right for two neighbours. A cue is a *point* — a
> trigger. This thing is an *interval*, a stretch of screen. Keep `cue` for the marker in the
> script (`[MAP: x]` genuinely is a direction at a point) and for the runtime trigger the JTGS app
> fires against the audio — `CueStore` and `VisualCue` read correctly as-is. The document object is
> a **slide**.

---

## 4. The authoring prompt

`AIOrchestrator` already watches the text as it is written and calls back on *sentence completion*:

```swift
func textMonitor(_ monitor: TextMonitoringService,
                 didCompleteSentenceWith lastFourSentences: [String],
                 fullText: String)
```

That is the hook. It fires at a natural pause rather than mid-thought, which is the difference
between a suggestion people keep and one they switch off. `DraftExtensions+AI` already has the
generation patterns (`generateAIDescription`, `summarize`, `improveWriting`).

The flow: the author writes a paragraph near a chart → at the sentence boundary the assistant
offers *"put this in the deck?"* → on accept, it tags the span and drafts the slide text into the
document, where the author edits it like any other prose.

**Design constraint:** the offer accrues, it does not block. A modal that interrupts writing to ask
about a figure is a feature nobody survives. Non-modal, dismissible, and re-offerable.

---

## 5. What I got wrong, and the narrow thing that survives

An earlier draft of this proposed flagging model-generated prose *as generated*, so a signature
could distinguish it from the author's words. That is wrong, and for the reason above: the author
edits the text, so the flag is stale the moment it matters, and the author is responsible for what
they sign regardless of who typed the first draft.

What is worth recording is the provenance of the **binding**, not the words: did the author bind
this graphic themselves, or did the assistant suggest it and the author accept? That is `boundBy`,
it never goes stale because accepting is a one-time act, and it should stay advisory — useful for
"show me what I accepted without reading," never load-bearing.

---

## 6. Open questions

1. **What happens to text typed at the edge of a slide.** Not a question about how a slide is
   stored — a slide spanning three paragraphs tags all three runs, that is settled. This is about
   *editing*: when the caret sits exactly on the boundary and the author types, does the new text
   land inside the slide or outside it?

   ```
   ┌── slide s-3 ────────────────────────────────┐
   │ The Jordan rift runs the length of it.      │▌← type here: inside s-3, or after it?
   └─────────────────────────────────────────────┘
   ```

   An editor takes typing attributes from the character *before* the caret, so by default the new
   text joins the slide. Usually right — you are continuing the thought. But the same rule means
   text typed at the junction between two adjacent slides joins the *first* one, and text typed
   just after a slide ends joins the slide rather than becoming the ordinary prose that follows it.
   A slide can quietly grow every time someone edits near its end.

   No default is correct in all three positions. **Resolved as a UI problem** — see "Seeing the
   span: the boundary pin" in §2. The span becomes visible, so the author can see what they are
   extending; the boundary becomes draggable, so they can fix it directly rather than hunting for
   an invisible edge. What remains open is narrower and listed below as (7): what dragging a pin is
   allowed to do.
2. ~~**`EntityKind` is in the wrong module.**~~ **Done.** It now lives in
   `Common/Models/EntityKind.swift` with `case slide`, beside the schema that carries it. The
   `NSAttributedString.Key`s and the codec stayed in thesis — naming a tag is shared, carrying one
   through an editor is not. `indexEntityType` became Optional: `.slide` maps to no
   `IndexEntityType`, because how a document presents itself is not something anyone searches for.
3. **Order overrides vs. document order.** `ordinal` is proposed as an override, but an override
   that is set on every slide *is* a manifest, with all the drift a manifest brings. Possibly it
   should not exist and reordering should mean moving the prose.
4. ~~**Text-only slides.**~~ **Resolved by the anchor.** A slide with nothing to draw still has an
   anchor `ObjectRun`; there is no `graphic: nil` special case and no second storage shape. What
   remains open is narrower: whether the *authoring* side should offer a text-only slide at all, or
   whether every slide should have to earn its place with a figure.
5. **Orphans and widows.** An anchor whose `slideID` matches no prose, or prose whose anchor was
   deleted. Linking by id rather than containment is what buys the figure-on-another-page case, and
   this is what it costs. The deck should probably render an anchor with no prose (a figure is
   still a slide) and ignore prose with no anchor, but neither is decided.
6. ~~**Where do these notes live?**~~ **Agreed: `Common/Documentation/`, not yet done.** This file
   and `VARIABLE_OBJECT_KIND.md` both describe the shared format and both sit in
   `thesis/Documentation/` by precedent. They move when something else is touching these paths
   anyway — moving docs on their own churns history for no build benefit. Recorded so it is not
   re-argued.
7. **What a dragged pin is allowed to do.** Dragging re-applies the attribute over a new range, so
   the question is what ranges are legal. Past its opposite pin (inverting the span)? Across
   another slide's prose — does that steal the paragraphs, or refuse? Onto a paragraph already
   tagged for a different slide? The permissive reading is that slides may overlap and the deck
   shows a paragraph twice; the strict one is that a paragraph belongs to at most one slide and a
   drag that would violate that stops at the obstacle. Strict is easier to explain and easier to
   undo, and is the default unless the paper case argues otherwise.
8. **What the pin looks like in a right-to-left or wrapped line.** A boundary lands between two
   characters, but a rendered pin needs a point. At a line wrap the same boundary has two plausible
   positions — end of one line, start of the next — and the choice is not cosmetic when the author
   is trying to drag it.
9. **Flow-with-marks vs. the stored partition.** Movable page breaks want a flow; streaming wants a
   partition. Authoring in a flow and cutting at the marks on save keeps both, but makes two
   representations that have to agree — and a disagreement between an editor form and a stored form
   is precisely the bug class that added a blank line per open for who knows how long.
10. ~~**What "an intelligent amount" is.**~~ **Decided: concept drift.** A boundary is where the
    concepts stop matching, scored with the affinity function already used for search re-ranking —
    the same evidence already serving similar-content and authorship-divergence, asked a different
    question. See "What the suggestion is made of" in §2. What remains open is the *positional*
    half: the server's concept records have a `location` field and `citation_edges` has
    `citing_page`, and neither is populated today.
11. ~~**Whether a slide may cross a page break.**~~ **Decided: it may not.** A slide is prose bound
    to a figure, so a break inside one would separate a figure from its own discussion — the one
    thing pagination should never do.

    The consequence is stronger than the rule and is worth stating: **a page break can only land on
    a slide boundary.** Pages are therefore unions of consecutive slides, which is also what makes
    the ≥1-slide invariant hold automatically rather than by checking. The two mechanisms collapse
    into one — choosing a page break is choosing *which* slide boundaries are also page boundaries.

    Still open underneath it: prose belonging to no slide at all. If pages are unions of slides,
    untagged prose has no home. Most likely it attaches to the slide it follows for pagination
    purposes without becoming part of that slide's deck content, but that is a third relationship
    between prose and slide and deserves more thought than a parenthesis.

---

## 7. Traps found while scoping

⚠️ The trap already recorded in `VARIABLE_OBJECT_KIND.md` is still live: `RichAttributeRun`,
`encodeAttributes` and `decodeAttributes` in `thesis/RichAttributes.swift` are **dead code,
referenced nowhere**. Extend those instead of `RichTextCodec` and the slide tag silently never
persists.

⚠️ `VARIABLE_OBJECT_KIND.md` has gone stale in its file paths. It routes the shared model to
`451Core/Sources/Core451/Models/` and says the model is "mirrored into Signator's own copy" — that
mirroring is gone. `Common/` is compiled into both targets, `451Core/Sources/Core451` is a symlink
to it, and Signator no longer has a private `Document451.swift`. The design still holds; the
addresses do not.

⚠️ Adding `case slide` to `EntityKind` is safe for stored documents *because* the vocabularies were
opened up — an older reader meets an unknown term and carries it rather than throwing. That is the
whole reason to have done that work first. It also means the raw string `"slide"` is permanent once
a document carrying it leaves this machine.
