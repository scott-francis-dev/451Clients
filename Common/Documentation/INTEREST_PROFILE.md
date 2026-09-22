# Interest over time — the trail is in the documents

**Status:** design only. Nothing here is built. The client has one inert type (`ConceptProfile`);
the server has a complete, unwired apparatus that does a cruder version of this in the wrong place
(§7).

A document generates tags. 268 documents generate 268 insular tag sets, and none of them says what
the person writing them is *about*. This note is how those become one thing with a shape over
time.

---

## 1. The document is the store. There is no second memory.

The governing constraint, and everything below follows from it:

> **A person's ideas and the trail of what they did belong in the document itself.**

Not in a sidecar file, not in a private database that shadows the documents, and **not in
markdown**. A 451 document is already the durable, signed, portable, author-controlled record of a
piece of work. Inventing a parallel store to remember what the documents already say would create
a second copy with none of those properties, and the copy would be the one that leaks.

So there is no ledger to design. **The 268 documents are the ledger.** Anything this note calls a
profile is a **derived index over documents you already hold** — a cache, rebuildable from the
documents at any time, and never authoritative. If it is lost, it is recomputed. If it disagrees
with the documents, it is wrong.

This also settles custody without a new mechanism. The boundary is already drawn, by the document:
the author decides what a document says, whether it is signed, and whether it is published. A
profile derived from documents inherits that boundary instead of needing one of its own.

And if a profile ever needs to be an artifact a person reads, edits and shares, **it is a
Document451** like everything else here. It is not a text file in a directory.

---

## 2. Tagging is the orthogonal axis

Prose runs front to back. One document is a line. The tags are what let you cut *across* 268 of
them — the dimension the prose does not give you, and the reason tags are not merely metadata.

That is what the tag layer is for and what it must stay good at. It is already where it belongs:
`TextRun.attrs.entityType` and `entityPayload` carry a concept on a span, and a confirmed tag is
the only thing about a span that survives a save (`ConceptDecoration`). Concepts tagged in your own
documents are, by construction, the record of what you have written about.

**Documents, concepts and objects are one vocabulary, not three.** `IndexEntityType` already has
`document` sitting as a peer of `concept`, `equation`, `figure` and `variable`, and
`citation_edges` already stores the polymorphic reference because "which documents cite X" needed
X to be any of them. A profile is the same X with a different verb:

> `citation_edges` says **document A cites X.**
> An index says **this person's documents engage X, in way W, at time T.**

So one index keyed by `(entity_type, entity_key)`. A fourth kind later is a new enum case, the way
`.variable` was.

---

## 3. What is missing from the envelope

People ingest forty things to write one. Those forty are the trail — and under §1 they belong in
the document being written, because that is what they informed.

`Document451` is Dublin Core-shaped and has `subject`, `contributor`, `provenance`, `identifier`,
`doi`. It has **no field for sources consulted.** That is the one real gap this design opens, and
it is an envelope change, not a database:

- a consulted source is an `IndexEntityType` reference — usually `document`, sometimes `concept`
- with a kind from §4 and a timestamp
- written into the draft as it is drafted

Which yields the strongest claim in this note, and the one worth arguing about: **if it did not
inform a document, it is not part of your trail.** Reading with nothing open leaves no record.
That is a deliberate floor, not an omission — it is what stops this becoming ambient surveillance
of a person's attention, and it costs little, because reading that never reached any document is
exactly the reading that had no consequence.

`citation_edges` is the published half of the same idea: a citation is a consulted source the
author decided to declare. A consulted-source list is the part that does not rise to a citation —
which makes it a **pre-citation graph**, and the best available evidence for what a *section* is
about, because the sources someone consulted while writing a passage describe it more reliably
than its prose does. That feeds the sawtooth in `CONCEPT_TOPOLOGY.md` directly.

---

## 4. Two kinds of engagement, kept apart

| kind | what it means |
|---|---|
| `authored` | the person wrote it and confirmed the reading. Strongest, and already persists |
| `cited` | consulted, and declared. Unambiguous; `citation_edges` already records it |
| `consulted` | opened while drafting, not declared |
| `surfaced` | offered during drafting and not opened. Arguably *negative* evidence |

**Instrument `cited` first.** It is the only rung needing no calibration — a citation is a fact
where dwell is a threshold somebody has to choose — and it already has a home.

The `kind` must survive every rollup, for two reasons. Forty-to-one means raw counts would make an
index a picture of browsing rather than of work. And the right weighting between writing and
consulting is unknown, so baking a ratio into the index is unrecoverable. **The kinds merge at
query time with explicit weights, and never before.**

The thirty-nine that did not convert are not noise. They are one of *rejected*, *background*, or
*not yet written about*, and those are very different futures.

---

## 5. Time: buckets, not decay

Exponential decay is the obvious answer and the wrong one. It is lossy and irreversible: a year
spent on maritime law is erased, and **returning to an old subject is itself a strong signal**
whose evidence decay has destroyed.

Buckets keep it — day, week, month, year, rolled up as they age. Sixty days at day granularity, a
year at week, then months, then years forever. Kilobytes.

But the real reason is §1: since the documents are the store, **the index is always an append and
never a recompute**, and can be rebuilt by rewalking the documents. The 269th document adds its
tags to today's bucket. A mutable weight vector drifts, cannot be audited, and cannot be recovered
after a bad tagging run or a pack update.

---

## 6. Depth does three jobs

Every concept has ancestry through `P279`, and `CONCEPT_TOPOLOGY.md` already uses depth as a
presentation control — level 4 for an overview talk, level 6 for a seminar. The same number does
three things here, which is why this design stays small.

**Recency and the long arc are one mechanism.** Deep tags — *Halakha*, *Second Temple period* —
are what someone is working on now. The same events rolled to their ancestors — *Judaism*,
*ancient history* — are what they are about. One index, read at two depths; not two systems with
two decay constants.

**Rollup is a join against `parents`, never a table.** Materialising it goes stale the moment the
pack updates.

**Depth is the custody dial.**

| | |
|---|---|
| "consulted a specific paper on Second Temple Judaism" | depth 6 — identifying — stays in the document |
| "works on ancient history" | depth 3 — aggregate — may be summarised outward |

A caveat that must not get lost: depth is not uniformly meaningful across branches (open question 2
in `CONCEPT_TOPOLOGY.md`), so a global threshold is blunt. It is defensible as a privacy floor
precisely because blunt in the safe direction is the right failure.

---

## 7. What exists, and what does not

**On the client:** `ConceptProfile` — weights and `affinity(for:)`, deliberately inert, no
persistence, no `Codable`, no network path. Nothing populates it. Its two open questions are the
two this note answers: it is built from documents, and the public and private halves are separated
by the document boundary rather than by being two objects.

**On the server** (`SearchIndexService.swift`), and this is worth knowing before anything is built:

| | |
|---|---|
| `user_context (persona_id, concept_label, qid, weight, last_seen, hit_count)` | table exists |
| `recordInteraction(personaId:conceptLabels:)` | **written, called by nothing** |
| `contextBoost`, computed from `user_context` | wired through to the search route |
| `search_history` + `recordSearch` | written, called by nothing |

⚠️ A server-held interest profile is already built and one call site from live. It is the wrong
shape in every respect argued here — keyed by `concept_label` rather than qid, one mutable weight
capped at 5.0, `hit_count` and `last_seen` instead of buckets, no `kind`, no `entity_type` — and it
accumulates **on the server**, which under §1 is the wrong place by construction, because it is a
record of a person that is not in any document they control.

**Nothing records consulted sources anywhere**, and `Document451` has nowhere to put them (§3).
`citation_edges` records the declared half only.

---

## 8. Open questions

1. **What happens to `user_context` and `search_history`.** Live but unreachable code implementing
   a design this note rejects is worse than either deleting it or finishing it.
2. **Where consulted sources sit in the envelope** — a new field, or `attributes`, and whether
   they are inside the signed payload. A trail that can be edited after signing says less than one
   that cannot; a trail that cannot be edited is a trail the author cannot retract.
3. **Where the depth threshold sits**, given depth is not comparable across branches.
4. **Whether the index is per-persona.** `user_context` assumes so and nothing has confirmed it.
5. **How location rides along.** Identical depth problem — a country is safe, a street address is
   not — and it should share the envelope and the threshold rather than inventing a second rule.
