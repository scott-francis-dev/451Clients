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

### Correction: the ban is on crossing branches, not on using context

Stated as "never disambiguate by fit", the rule above forbids too much, and the real pack shows
why. `bishop` is claimed by 28 concepts and they are **two situations at once**:

- `Q134` is the chess piece — minor piece, long-range piece, game piece.
- `Q29182` is the cleric — ordained minister, priest, head of a diocese.
- and then 26 specialisations of the cleric, several of them ancestors of each other.

Both spellings of *bishop* are canonical labels, not aliases. Choosing between the chess piece and
the cleric is choosing a **branch**, and doing that by fit destroys the divergence signal exactly
as described. Choosing between *bishop* and *Latin Catholic bishop* is choosing a **depth within
one branch** — both readings have the same ancestry, so neither can be the lateral jump divergence
looks for, and taking either leaves the measurement unchanged.

So the rule is: **never use context to cross a cluster boundary; inside a cluster, use anything.**
`ConceptStore.ambiguity(of:)` computes the clusters by single-linkage over `distance`, and
`AmbiguityAnalysis.isCrossBranch` is the flag a disambiguator must respect. Single linkage because
a chain of specialisations is one sense even when its ends are far apart.

Where nothing has decided, the provisional reading is the **most general** member of the best
cluster. Over-specifying is a claim about the text that the text has not made.

### The other legitimate source: sentence-local language

A model reading "the planet's orbit" and concluding *planet* is using linguistic evidence, which is
independent of ancestry and carries no circularity. Scoped to the **document's topic** it is the
same trap wearing a different hat, so the scope is enforced rather than documented:
`ConceptDisambiguator.resolve` is handed a sentence and cannot see the document.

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

The pack itself now exists: `packbuild` on the corpus machine emits `concepts.sqlite` from
`p279.tsv` plus a `wdlabels` pass over the truthy dump — 288,076 labels and 309,868 aliases over
the 296,866-node interior, 97.0% label coverage, 63 MB on disk and 20.5 MB gzipped. It is
gitignored and fetched with `Scripts/fetch-concept-pack.sh`.

⚠️ **A document can be badly served by the skeleton and still look fine.** The jtgs script tags
236 spans at 0.70 over 27,836 words, which reads as sparse-but-clean until you ask what is
missing: *Israel* and *Jerusalem* are absent from the pack entirely, being instances rather than
classes, while *Jesus*, *Torah*, *Judaism*, *messiah* and *covenant* are present and were excluded
only by the threshold. Two different failures with the same symptom, and only one of them is
fixable by turning a dial.

⚠️ **What the pack is missing is instances, not leaves — and I had this wrong.** A surface form
shared between a concept the pack holds and one it does not resolves to the held reading alone,
confidently and sometimes wrongly: `mercury` reads as unambiguous because only the element is
present. But the planet `Q308` is **not a dropped P279 leaf.** It is absent from the P279 graph
altogether, because a planet is an *instance* of its class rather than a subclass of anything.

Measured, for the nouns the jtgs script is full of:

| | P279 | P31 |
|---|---|---|
| Israel `Q801` | **absent** | country, geographic region |
| Jerusalem `Q1218` | **absent** | city |
| empire `Q34266` | **absent** | sovereign state |
| Mercury, the planet `Q308` | **absent** | … |
| Torah `Q7325` | child 1, parent 66 | ✓ shipped |
| Jesus `Q302` | parent 1 | ✓ shipped |

So `--include-leaves` would build a 512 MB pack that still holds none of them. The **class**
vocabulary is in the skeleton and correct — `human`, `star`, `taxon`, `human settlement`,
`painting` are all interior nodes. What is missing is the named things.

An instance is cheap in the way a class is not: one P31 edge inherits the whole ancestry the
skeleton already ships, so it costs a label, an alias or two, and an edge — no new hierarchy. The
expensive part is that there are **119,228,052 of them**, and 57% is not prose vocabulary at all:

| | |
|---|---|
| scholarly article | 45,882,913 |
| human | 13,652,995 |
| Wikimedia category | 5,833,539 |
| taxon | 3,848,369 |
| star | 3,281,395 |
| galaxy | 2,094,351 |
| Wikimedia disambiguation page | 1,528,550 |
| gene / protein | 2,245,746 |

So the open question is not whether to add instances but **which**, and that is open question 0
again — one pack or a per-discipline set — arriving from the other direction.

⚠️ **The positional and qid columns are not populated.** The only construction site writes
`document_id` and `concept_label` and nothing else — no qid, no location, no confidence. Every
reading in this note needs at least qid and position, so the substrate is a per-document *bag* of
labels today, and a bag cannot show a walk.

**On the client** (`Common/`, `thesis/`):

| | |
|---|---|
| `ConceptStore` (`Common/Services/`) | protocol: surface form → candidates, ancestry, depth, LCA, distance |
| `InMemoryConceptStore` | conformance over a `ConceptPack`; builds the closure at load |
| `ConceptTagger` (`Common/Services/`) | longest-match n-gram walk over prose → `[ConceptMatch]` |
| `Concept`, `ConceptMatch`, `ScoredConcept` (`Common/Models/`) | the vocabulary |
| `ConceptProfile` | affinity scoring, deliberately inert. Nothing populates it — see `INTEREST_PROFILE.md` |
| `EntityKind.concept` spans | positional concepts *in the document* — local, no round trip, and they move with edits |

The store is on-device because the tagger asks a question per n-gram, several per word: a round
trip per n-gram is not a slow version of this feature, it is a different one. The server's tables
stay authoritative for anything cross-document.

`InMemoryConceptStore` is sized for a curated subset — roughly 20k concepts is comfortable on a
phone, 200k is not, and at that point the protocol exists so a SQLite-backed conformance replaces
it without reaching any caller. Holding Wikidata on a device was never the plan.

**The tagger does not disambiguate by fit to the document**, and this is load-bearing rather than
unfinished: preferring the reading whose ancestry matches the established threads is the divergence
test with its sign flipped, so a tagger that did it would erase divergence by construction. An
ambiguous form keeps every claimant and is marked `isAmbiguous`; deciding is a caller's job, and a
caller measuring divergence should treat an ambiguous span as *no evidence* rather than take the
best guess.

⚠️ **There is no pack.** The store is real and tested against a hand-built twelve-concept
hierarchy; nothing builds a `ConceptPack` from Wikidata, and nothing ships one. That is the next
piece of work and it is a data-pipeline job, not a client one — the shape of the pack (labels,
aliases, and `P279` parent edges; *not* the closure, which is derivable) is what a builder has to
emit.

`LiveConceptTagger` is what calls it: one block of prose, re-tagged at each word boundary over a
three-word lookback window, emitting `appeared` / `withdrawn` so a caller can flash a pin on a new
tag and retract one a longer form swallowed.

**Word boundaries, not sentences, and the cost argument settles it.** A lookup against the real
pack is **7.1 µs**, so a completed word at three-word lookahead is ~43 µs. What would actually
stutter is re-tagging a *document* per keystroke, which is why the unit is a block and the window
is bounded — not a slower cadence. Waiting for sentence-end would also put the pin after the moment
the author was looking at the word, and that moment is the cheapest author-confirmation available.

Ancestry walks are deliberately *not* in that path. Depth, the sawtooth and divergence all need
them, none needs to be current to the keystroke, and a caller can run them when the typing stops.

**What running it on real prose changed.** `451 concepts <file>` tags text against the real pack,
and three things only showed up there:

- `is a` matched `instance of` — a Wikidata *property*, tagged out of two grammatical words. The
  tagger rejected a span that was *entirely* stopwords but not one that merely began or ended with
  one. It now rejects both edges; interior stopwords stay welcome, so "field of study" and
  "House of Lords" are unaffected. The same fix stopped "the sun" reporting a span a character
  wider than the concept.
- **The bar was quietly deciding what words mean, and hiding ambiguity while it did.**
  `minimumConfidence` pruned candidates *inside* a span, and since clustering runs over whatever
  candidates survive, the sense a span resolved to moved with a display setting: `Jewish community`
  read as *Jewish community* at 0.70 and *qahal* at 0.60. It also filtered weak competing readings
  away before anything could observe that they competed — the same 236 matches report **2 contested
  spans before the fix and 11 after**. That is the failure this note warns about in "The trap",
  arriving through a threshold rather than through a disambiguator. The bar now judges a span on its
  best reading and drops the span or none of it.

- `minimumConfidence` needed calibrating against a real document, and the first reading of it was
  wrong. **A single word cannot score above 0.60** — 0.35 base, +0.10 unique, +0.15 for a
  mid-sentence capital — so any bar above 0.60 excludes single words by construction. Over 27,836
  words: 0 → 9,299 matches (including `moved`, `toxic`, `small`); 0.45 → 1,260; 0.60 → 485;
  0.70 → 236, **all of them compounds**. On the Bible-study script 0.60 was the readable line
  (*Judaism*, *Torah*, *Aramaic*, *Persians*), and 0.70 removed every one of them for being one
  word long. The library default stays 0 — the bar belongs to the caller — but the measurement now
  lives in the doc comment instead of an assumption.
- **The one that would have shipped as a bug.** Typing "contract law" matches `contract` the
  instant the space arrives, and `contract` is an alias of `written contract`; "heavy metal" goes
  through `heavy aircraft`. A pin drawn on each new match would show a confident wrong reading and
  then retract it. `LiveConceptTagger` now holds the trailing match in `tentative` and reports it
  in `appeared` only once a completed word sits after it — one word late, which nobody notices,
  rather than immediate and wrong.

⚠️ **The pins do not exist.** `app.entityType` round-trips through `RichTextCodec` and nothing
draws it; `EditorToolbarOverlay` has bold/italic/underline with empty action closures. Rendering is
the open piece, and a confident tag and an ambiguous one must not look alike — if they do, the one
moment an author would catch a wrong reading is spent on tags that needed no attention.

⚠️ **No disambiguator is implemented.** `ConceptDisambiguator` is a protocol with no conformance,
so `provisional` — most general of the best cluster — is what a caller gets today.

⚠️ **The watcher that exists is not the watcher described.** `TextMonitoringService` fires when the
last non-whitespace character is a period and hands the delegate the last four *sentences*. The
concept tagger wants space and newline boundaries with one-to-three-word n-grams — an order of
magnitude more often, with a lookup each time. Different trigger, different latency budget, and the
existing one feeds `AIOrchestrator`, so it cannot simply be repointed.

## Open questions

0. **What builds the pack.** Which slice of Wikidata, pulled how, refreshed when — and whether the
   device gets one pack or a per-discipline set. A pack's depths are relative to its own frontier,
   because a root is a concept with no parents *in that pack*, so this choice reaches all the way
   into the depth reading.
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
