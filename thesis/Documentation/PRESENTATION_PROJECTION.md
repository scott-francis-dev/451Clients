# The latent presentation — scoping

**Status:** design, decisions *proposed not made*. Companion to `VARIABLE_OBJECT_KIND.md`, and it
reuses that document's carrier pattern wholesale — read it first.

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
// RichAttributes.swift — extend the existing vocabulary
enum EntityKind: String, Codable, CaseIterable { case concept, location, variable, slide }
```

```swift
// Layer 1 — shared, app-agnostic, lives beside Document451 in Common/Models/
struct SlideManifest: Codable, Equatable {
    var slideID: String       // groups the runs that make up one slide
    var graphic: GraphicRef?  // what is on screen; nil = text-only slide
    var title: String?
    var ordinal: Int?         // presentation-order override; nil = document order
    var include: Bool         // the author's decision, and the only thing the deck really needs
    var build: Bool           // same base, one more layer (jtgs `MAP+`)
    var boundBy: Origin?      // .author | .accepted — see §5
}

enum GraphicRef: Codable, Equatable {
    case object(String)   // an ObjectRun inside the span — equation, chart, graph, image
    case asset(String)    // a named asset not yet drawn — jtgs `jordan_rift`
}
```

### Why `slideID` is load-bearing

`Attributes` hangs off a `TextRun`, and runs live inside a `Block`. A slide covering three
paragraphs is three blocks and at least three runs. Without a shared id there is no way to tell
*one slide spanning two paragraphs* from *two adjacent slides* — the runs look identical either
way. Consecutive runs sharing a `slideID` are one slide; a change of id starts the next.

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

### What changes in the jtgs document

| today | under this design |
|---|---|
| `ObjectRun(kind: .custom, state: {role: "cue", …})` | a span over the narration, `entityType: "slide"` |
| `state.cue = "map"` | `graphic: .asset("jordan_rift")`, kind carried by the asset |
| blocks tagged `jtgs.slide` | unchanged — these are the *graphic's* on-screen text, for the self-drawing kinds, and they stay editable blocks |
| untagged paragraphs = narration | unchanged — narration is the speaker's text and the slide's span |
| `wordStart` / `wordEnd` stored | derived at export |

The `jtgs.*` prefix goes away with the promotion: this stops being one app's private vocabulary.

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

1. **Typing at a span boundary.** `NSAttributedString` inherits attributes from the preceding run,
   so text typed at the end of a slide joins that slide. Probably right. Typing at the *start* is
   the ambiguous one, and there is no default that is correct for both.
2. **`EntityKind` is in the wrong module now.** It lives in `thesis/RichAttributes.swift` while
   `RichDoc` has moved to `Common/Models/`. If slides are a property of every 451 document — and
   that is the premise of this note — `EntityKind` has to move to `Common/` alongside it, or
   Signator and jtgs can read the attribute and not name it.
3. **Order overrides vs. document order.** `ordinal` is proposed as an override, but an override
   that is set on every slide *is* a manifest, with all the drift a manifest brings. Possibly it
   should not exist and reordering should mean moving the prose.
4. **Text-only slides.** `graphic: nil` allows a section-heading slide. Whether that is a feature or
   a way to accidentally turn a whole paper into a deck is untested.
5. **Where do these notes live?** This file is in `thesis/Documentation/` by precedent, describing
   something that is now mostly `Common/`. Both this and its companion probably belong beside the
   code they describe.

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
