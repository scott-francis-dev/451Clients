# Concept topology — depth, the sawtooth, and divergence

**Status:** the substrate is partly built and the reading of it is not written down anywhere. This
note fixes the second half. Client side belongs in `Common/` or `thesis/`; the tables are already
on the server.

A document walks through concept space. Wikidata's `P279` (subclass of) makes that space a
hierarchy, so every concept a document mentions has a path up to a root, and the shape of the walk
says things about the document that its words do not.

Three readings of that walk, which are **three different signals and must not be conflated**:

| reading | movement | what it means | what it is for |
|---|---|---|---|
| **depth** | where you are | the complexity level the writer is operating at | presentation detail, reader level |
| **sawtooth** | down, reset, down again | one argument completed, the next begun | **page boundaries** |
| **divergence** | sideways | material that does not belong to this document's threads | authorship divergence, similarity |

## Depth is complexity, not importance

A writer opens with a general thesis and descends — level three, four, five, six — and a deeper node
is not a more important one. It is a more specific one. That distinction is the whole reason depth
is usable: it measures *how far into the detail the prose currently is*, which is a property of the
writing, not a judgement about it.

## The sawtooth is the page signal

Descend, reset, descend again. Case law deconstructs an argument, takes it deep, resets and does it
again — twenty to forty times in a brief. A complex academic paper might sawtooth four times.

**A reset is where a page ends.** This corrects the looser claim in `PRESENTATION_PROJECTION.md`
that a boundary is "where the concepts stop matching": drift is too coarse, because the concepts
also stop matching when the writer merely goes *deeper*, and descending into detail is the one
place a page should definitely not break. The signal is specifically the **upward reset followed by
descent into a different sub-branch**, not change as such.

Which gives a free validation: the expected number of resets is a genre fingerprint. Detect forty
page breaks in an academic paper and the detector is wrong, not the paper.

## Divergence is lateral, and the closure table already computes it

Divergence is *not* the reset. A reset back to level three is the sawtooth doing exactly what it
does — normal, expected, not a divergence event. Divergence is a lateral jump: material whose
ancestry does not meet the document's established threads until improbably high up.

"Shares no ancestor" is too binary a test, because everything meets at `entity` eventually. The
measurable version is the **lowest common ancestor**, and `concept_closure` is already the right
shape for it:

```sql
-- concept_closure(qid, ancestor, depth), PK (qid, ancestor), indexed (ancestor, depth)
-- LCA of A and B: the deepest ancestor they share.
SELECT MAX(a.depth) FROM concept_closure a
  JOIN concept_closure b ON a.ancestor = b.ancestor
 WHERE a.qid = :A AND b.qid = :B;
```

Distance is then the path through it — `(depth(A) - depth(LCA)) + (depth(B) - depth(LCA))`. One
join against an already-indexed table, which is exactly what the closure was precomputed for:

> Precomputed transitive closure rather than a parent-edge list: recursive CTEs at query time will
> not meet the type-ahead latency budget.

**Measure against threads, plural.** A paper carries two to four lines of argument, so divergence
has to be distance to the *nearest* established thread rather than to a single branch. Otherwise
every interdisciplinary document reads as permanently diverging, which is both wrong and the
opposite of useful — interdisciplinary work is where this measurement would earn its keep.

## The trap: divergence and disambiguation are the same test

An ambiguous n-gram — *May*, *Turkey*, *Mercury* — resolves to the wrong qid, and a wrong qid looks
exactly like a lateral jump. There is no signal separating "the writer changed subject" from "the
tagger guessed wrong".

The tempting fix is to disambiguate by fit: prefer the reading whose ancestry matches what the
document is already about. That cannot be used here, because **fit-to-branch is the divergence test
with its sign flipped.** Use it to disambiguate and divergence becomes undetectable by
construction; the tagger will have quietly removed every instance of the thing being measured.

So disambiguation has to come from somewhere else — confidence from the match itself, preferring
multi-word n-grams over single words, or an explicit author confirmation. `document_concepts` has
a `confidence` column for this. It defaults to `1.0` and nothing ever writes it.

## Depth pays for itself twice

Because depth is the complexity level, it is also a **presentation control**. A deck can be
rendered at level ≤ 4 for the overview talk and expanded to 6 for the seminar, from the same
document, with no extra authoring. The same number that drives the sawtooth and the page break also
gives the deck its hierarchy — see `PRESENTATION_PROJECTION.md`.

## What exists, and what does not

**On the server** (`S451/Sources/S451/SearchIndexService.swift`):

| | |
|---|---|
| `concepts` (qid, label, description, aliases) | exists |
| `concept_closure` (qid, ancestor, depth) | exists, indexed `(ancestor, depth)` |
| `document_concepts` (document_id, qid, concept_label, confidence, location, concept_type) | table exists |
| `citation_edges`, PK includes `citing_page` | exists |
| FTS5 virtual tables, `unicode61 remove_diacritics 2` | exists |

⚠️ **The positional and qid columns are not populated.** The only construction site writes
`document_id` and `concept_label` and nothing else — no qid, no location, no confidence. Every
reading in this note needs at least qid and position, so the substrate is a per-document *bag* of
labels today, and a bag cannot show a walk.

⚠️ **Meilisearch is still wired in** (`ServiceContainer` still returns it as the active search
service) alongside the FTS5 tables. Whichever is authoritative, both being present means it is not
obvious from the code which one a query actually hits.

**On the client** (`Common/`, `thesis/`):

- `ConceptProfile` — affinity scoring, on-device, deliberately inert. Nothing populates it.
- `EntityKind.concept` spans — positional concepts *in the document*, which is the right source for
  anything that has to react while the author types: local, no round trip, and they move with edits.
- **No Tier-1 on-device Wikidata store.** Nothing in either client directory holds scalar Wikidata
  properties for offline answering; that is design, not code.

⚠️ **The watcher that exists is not the watcher described.** `TextMonitoringService` fires when the
last non-whitespace character is a period and hands the delegate the last four *sentences*. The
concept tagger wants space and newline boundaries with one-to-three-word n-grams — an order of
magnitude more often, with a lookup each time. Different trigger, different latency budget, and the
existing one feeds `AIOrchestrator`, so it cannot simply be repointed.

## Open questions

1. **Where the reset threshold sits.** How far up counts as a reset rather than a step back, and
   whether it is absolute (to level ≤ 3) or relative (up by ≥ 2 from the local maximum).
2. **Whether depth is comparable across branches.** Wikidata's hierarchy is not uniformly deep, so
   level five in one branch is not level five in another. Any absolute threshold assumes a
   uniformity that does not exist, which may mean normalising per branch.
3. **Whether divergence is a document-level or a span-level measurement.** Authorship divergence
   suggests document level; page boundaries need it per span; they are unlikely to want the same
   window.
4. **Client-side closure.** The closure table is on the server, and live boundary suggestion while
   typing cannot afford a round trip per n-gram. Either a subset ships to the device, or suggestion
   runs only against `EntityKind.concept` spans already in the document.
