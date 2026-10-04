# Writing Horizons

*How the editor knows where the author is in a discussion, and what it does about it.
Written 2026-09-25, from a working session nailing the vision down. The goal, stated once
and binding on everything below: **make writing faster.** Every mechanism here is judged by
whether the author stays in the document instead of leaving it to go find what the document
already implies they need.*

## The coordinate system

An extraction pipeline indexes Wikipedia, arXiv, and selected legal, medical, and news
sources. The editor tags prose as it is typed. Both file what they find under **Wikidata
QIDs**. That shared addressing is the load-bearing decision: when the editor knows the
author is at Q527601 (*amorphous metal*), everything the pipeline has filed under Q527601
is retrievable by exact key — no fuzzy matching, no embedding similarity, no reconciliation
step between what the editor sees and what the corpus holds.

**Wikidata is the coordinate system, not the truth.** Its ontology is weaker than it looks
from a distance, and we now know this empirically rather than by reputation: "We" reaches
*Wednesday* through an alias, "fell" is a Lake District hill, *power* is its own parent, a
fictional-dog class claims the surface "dog", labels are singular while prose is plural,
and adjectives are largely absent. None of this makes QIDs bad addresses; all of it makes
the P279 skeleton a thing to be **strengthened, not trusted**. The extraction pipeline is
the instrument for that: instance edges, main-subject links, co-citation — edges we derive
and own, hung on Wikidata's identifiers. The `ConceptStore` protocol was built so a richer
pack is a new conformance, not a rewrite.

## The three horizons

"Where is the author in the discussion" is one computation — a concept profile over tagged
spans — run at three window sizes, with different jobs and different refresh budgets:

| horizon | window | job | cadence |
|---|---|---|---|
| **Recency** | 3 paragraphs back from the caret, min ≈80 words | nominate the **primary concept** — what is being said *right now* | on typing pause |
| **Section** | the enclosing section | name the **active thread** of the argument | on paragraph boundary |
| **Document** | the whole document | hold the work's **territory**, against which divergence is measurable | idle / structural change |

The horizons are concentric, not independent: the recency profile is scored *against* the
section and document profiles. Agreement means the author is deepening a thread; a recency
profile the document profile has never seen is the interesting event — a new thread being
opened, or drift. That distinction (which the sawtooth/divergence readings in
`CONCEPT_TOPOLOGY.md` were designed for) is precisely what should change the sidebar's
posture: deepening → bring more of the same territory; diverging → surface *that this is
new* and start assembling the new territory.

The recency window is **three paragraphs with a floor of about eighty words** (decided
2026-09-25): keep taking earlier paragraphs until both are satisfied, so dialog and
one-line paragraphs cannot starve the window.

Nothing at any horizon runs per keystroke. The keystroke path stays what it is today:
dictionary lookup, honest ambiguity, pins. Horizons run when the author pauses, at costs
proportional to their window.

### The primary concept: the best orthogonal lift

Decided 2026-09-25. The default posture is respect: **assume the author knows what they
are writing about.** The editor is not a tutor. (The exception, worth detecting one day:
prose written like a prompt — question-shaped, seeking, researching. That is a different
mode and may deserve a different stage.)

So the primary concept is the **deepest recency theme that aligns with the section and
document profiles** — deepest, because specificity is where the author actually is;
aligned, because depth alone would let a stray mention outrank the discussion.

But academic writing advances by introduction: a new thought is brought in, then **aligned
with or distinguished from** what is already on the table. A recency theme with no footing
in the outer horizons is therefore not noise to suppress — it is an **introduction in
progress**, and it is the one moment the stage changes posture. Instead of deepening the
current territory, it helps the align-or-distinguish move: surface the new concept's own
territory *and* its nearest points of contact with the document's, so the author can do
either deliberately. That is the sense of "best orthogonal lift" — the concept that lifts
the discussion out of its current plane while still being anchorable to it.

## The stage

What the author sees, in the sidebar, driven by the horizons:

- **The primary concept**, named, with its place in the hierarchy — the panel that exists
  today is the seed of this.
- **Retrieved material** for it: the Wikipedia article, or the pipeline's extractions,
  run through the on-device model to summarize *cogently* — a paragraph the author can
  absorb without leaving the page, not a dump.
- **Citations**, three tiers (decided 2026-09-25): ones the author has made; ones they
  flagged as important; and candidates they have not cited yet and plausibly will.
  Importance for candidates is **reverse citation count** — how often the pipeline sees a
  work cited *by other papers* filed under the same concepts. And a second, orthogonal
  channel: when a cluster of concepts, an equation's structure, or a dataset's shape
  resembles something in the corpus, the similarity is itself a citation offer — the
  **out-of-line citation**, a work the current thread's lineage would never surface.
- **The author's own objects**: variables, constants, equations, charts, data. These are
  first-class members of the discussion, not decorations — when the recency window is
  about a quantity the author defined in section 2, the definition belongs on the stage
  (`VARIABLE_OBJECT_KIND.md` is the type story for this).

## The two constraints that survive everything

1. **Sense-picking stays sentence-local.** The horizons retrieve and display; they never
   decide what a word means. The moment "what the paragraph is about" picks senses, every
   sense confirms the theme and divergence is erased by construction. This is already
   enforced in the tagger and it is the one rule the horizons must not be allowed to bend.
   (Grammar is the exception that proves it: part-of-speech is *sentence*-local evidence,
   and the noun gate uses it freely.)
2. **The server records and retrieves; it never aggregates.** Horizons, profiles, and
   summaries are computed on-device. What the pipeline serves is corpus material filed
   under QIDs; what the author's behavior implies stays with the author.

## What exists today → what each becomes

| exists (2026-09-25) | becomes |
|---|---|
| `ConceptTagger` + plural fallback + noun gate | the sensing layer, unchanged in role |
| `LiveConceptTagger` (active block) | the recency horizon's input stream |
| `ConceptTrail` + hierarchy panel | the stage, currently showing raw trail + convergence |
| convergence themes (`themes(for:)`) | the primary-concept nominator, once windowed by horizon |
| `ConceptDisambiguator` socket (unimplemented) | on-pause Foundation Models call for contested *noun senses* only |
| confirmed tags persisted in runs | the document horizon's durable substrate |
| skeleton pack (288k concepts, P279 only) | augmented pack with extraction-derived edges |

## Open questions, deliberately not yet answered

1. **Alignment scoring for the lift.** What counts as "aligns with the section and
   document profiles" — shared-ancestor depth, overlap of theme sets, both? Needs a
   formula a single stray mention cannot game.
2. **Detecting prompt-mode prose.** The know-stuff presumption has an exception — writing
   that is seeking rather than asserting. What signal distinguishes them, and how sure
   must it be before the stage changes?
3. **Cadence and budget.** What may run on pause vs idle, and what the on-device model is
   allowed to cost at each tier.
4. **The flag gesture and the citation schema.** Candidate importance is decided (reverse
   citation count) — but what gesture marks a citation important, and what shape does the
   pipeline's citation graph take so "cite this next" and out-of-line offers are queryable?
5. **Section boundaries.** From document structure (headings) or inferred?
6. **Staleness.** When the author jumps between sections, which horizon results are worth
   keeping vs recomputing, and does the stage visibly age?
7. **Pack augmentation schema.** How extraction-derived edges coexist with P279 in one
   pack without the depth/divergence readings silently changing meaning.
