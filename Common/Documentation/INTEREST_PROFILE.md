# Interest over time — what a person is about, and how a server could know

**Status:** design only. Nothing here is built. The client has one inert type (`ConceptProfile`);
the server has a complete, unwired apparatus that does a cruder version of this and does it in the
wrong place. Both are described in §8.

A document generates tags. 268 documents generate 268 insular tag sets, and none of them says what
the person writing them is *about*. This note is how those become one thing that has a shape over
time, and what part of it may cross a wire.

---

## 1. Three kinds of thing, one vocabulary

Documents read, concepts tagged, and objects inside documents — equations, figures, variables,
constants — all carry weight. They are not three systems. **`IndexEntityType` is already the one
vocabulary for all of them:**

```swift
public enum IndexEntityType: String { case document, concept, equation, figure, variable }
```

`document` sits there as a peer of `concept`, which is the whole answer: an arXiv paper someone
opened is an `entity_type = document` row, a tagged span is `entity_type = concept`, a lifted
equation is `entity_type = equation`. Same shape, same index.

`citation_edges` already stores exactly this polymorphic reference —
`(entity_type, cited_key, cited_document_id, cited_qid, cited_literal)` — because "which documents
cite X" needed X to be any of those things. A profile needs the same X with a different verb:

> `citation_edges` says **document A cites X.**
> A profile says **person P engaged with X, in way W, at time T.**

So: one table keyed by `(entity_type, key)`, not three keyed by kind. Anything that needs a fourth
kind later gets it by adding a case, the way `.variable` was added.

---

## 2. Two streams, and why they must not merge in storage

`ConceptProfile` names the question this answers:

> Whether a public viewpoint and a private reading history are one object or two. They are
> different custody tiers: one is something a reader might publish, the other is something that
> should not survive the device.

They are two. **Authoring** is deliberate, is about work the person may publish, and is close to a
professional profile. **Reading** is incidental, is a record of attention rather than intent, and
is the half that should not leave.

Merging them into one weight vector merges the custody tiers, and then the private half travels
wherever the public half goes. So the stream's `kind` is preserved end to end — through the
rollups, not just at ingest — for two reasons:

1. **The ratio would drown authoring.** People ingest forty things to write one. Raw counts make a
   profile a picture of what someone browsed.
2. **The right weighting is unknown.** Bake a ratio into storage and it is unrecoverable. Keep the
   kinds separate and they can be re-weighted, excluded or audited forever.

Streams merge **at query time, with explicit weights**, and never before.

---

## 3. The evidence ladder

| kind | what it means |
|---|---|
| `authored` | the person wrote it, and confirmed the reading. Strongest, and the only kind that already persists — see `ConceptDecoration` |
| `cited` | reading converted into writing. Unambiguous, and `citation_edges` already records it |
| `dwelled` | engaged, unconverted |
| `opened` | contact |
| `surfaced` | offered and not opened. Arguably *negative* evidence |

**Instrument `cited` first.** It is the only rung that needs no calibration — a citation is a fact,
where dwell is a threshold somebody has to choose. It is also already in the schema.

The thirty-nine things read and not written about are not noise. They are one of *rejected*,
*background*, or *not yet written about*, and those are very different futures. Keeping them with
their kind intact is what allows that to be sorted out later rather than guessed at now.

---

## 4. Time: buckets, not decay

Exponential decay is the obvious answer and the wrong one. It is lossy and irreversible: someone
who spent a year on maritime law and has not returned to it has that year erased, and **returning
to an old subject is itself a strong signal** whose evidence decay destroys.

Buckets keep it. Day, week, month, year, rolled up as they age — roughly sixty days at day
granularity, a year at week, then months, then years forever. That is kilobytes.

The important property is not storage. It is that **the 269th document is an append, never a
recompute.** Its tags land in today's bucket; every reading of the profile is a query. A mutable
weight vector drifts, cannot be audited, and cannot be rebuilt after a bad tagging run or a pack
update. An append-only ledger can always be replayed.

---

## 5. Depth does three jobs

Every concept has ancestry through `P279`, and `CONCEPT_TOPOLOGY.md` already uses depth as a
presentation control — "level 4 for an overview talk and level 6 for a seminar". The same number
does three things here, which is the reason this design is small.

**Recency and the long arc are one mechanism.** Deep tags — *Halakha*, *Second Temple period* —
are what someone is working on now. The same events rolled up to their ancestors — *Judaism*,
*ancient history* — are what they are about. Not two systems with two decay constants: one ledger,
read at two depths.

**Rollup is a join, not a table.** Ancestry comes from `parents`; materialising it would go stale
the moment the pack updates.

**Depth is the custody dial.** This is what makes §2 workable rather than merely principled:

| | |
|---|---|
| "read a specific paper on Second Temple Judaism" | depth 6 — identifying — never leaves |
| "interested in ancient history" | depth 3 — aggregate — safe to send |

So reading can inform what crosses the wire **only above a depth threshold**. The specific keys
stay home; the ancestors travel. That is what lets a reading trail make the profile a *leading*
indicator — where someone is going, not only where they have been — without exporting what they
opened.

A caveat that must not get lost: depth is not uniformly meaningful across branches (open question
2 in `CONCEPT_TOPOLOGY.md`), so a single global threshold is a blunt instrument. It is defensible
as a privacy floor precisely because being blunt in the safe direction is the right failure.

---

## 6. Schema

```sql
-- Append-only. One row per engagement. Nothing is ever updated.
CREATE TABLE tag_event (
    entity_type TEXT NOT NULL,      -- IndexEntityType: document|concept|equation|figure|variable
    entity_key  TEXT NOT NULL,      -- qid for a concept, document id for a document, key otherwise
    kind        TEXT NOT NULL,      -- authored|cited|dwelled|opened|surfaced
    weight      REAL NOT NULL,
    occurred_at INTEGER NOT NULL,
    document_id TEXT,               -- the document this was found in or is about
    drafting_id TEXT                -- the document being WRITTEN when this happened, if any
);

-- Rolled up as it ages. `kind` survives; streams merge only at query time.
CREATE TABLE profile_bucket (
    period       TEXT NOT NULL,     -- day|week|month|year
    period_start INTEGER NOT NULL,
    entity_type  TEXT NOT NULL,
    entity_key   TEXT NOT NULL,
    kind         TEXT NOT NULL,
    weight       REAL NOT NULL,
    event_count  INTEGER NOT NULL,
    PRIMARY KEY (period, period_start, entity_type, entity_key, kind)
) WITHOUT ROWID;
```

`drafting_id` is worth more than it looks. "While drafting document 269, these forty were read" is
structurally `citation_edges` one step earlier — a **pre-citation graph**. It is also the best
available evidence for what a *section* is about, because the sources someone consulted while
writing a passage describe it more reliably than its prose does. That feeds the sawtooth directly.

---

## 7. What crosses to the server

Not the ledger. A **derived, depth-limited, author-inspectable summary**, and the three adjectives
are each load-bearing.

- **Derived** — an abstraction over documents, not the documents. "Works on ancient history and
  philosophy of science" is a different kind of disclosure from "just typed *Jerusalem*".
- **Depth-limited** — §5. Specific keys do not travel.
- **Author-inspectable** — the person must be able to read and edit what represents them, or it is
  a behavioural record they cannot contest.

On that last point: **SQLite is the store, markdown is the view.** The agent-memory pattern —
plain files at the root of where work happens — works because a person can open them. That is the
right property for the artifact a profile emits, even though the durable half underneath has to be
relational, because the rollup is a join against `parents` and a markdown file cannot walk
ancestry.

This re-enables `contextBoost`, which was deliberately zeroed. **That reversal needs stating as a
reversal.** The original reason was sound and has not evaporated; what changed is that the artifact
is now derived on-device and author-controlled rather than accumulated server-side without anyone
seeing it. If that property is ever lost, the reason to have turned it off comes straight back.

---

## 8. What exists, and what does not

**On the client:** `ConceptProfile` — weights and `affinity(for:)`, deliberately inert, no
persistence, no `Codable`, no network path. Nothing populates it. Its two open questions are the
two this note answers.

**On the server** (`SearchIndexService.swift`) — and this is the part worth knowing before
building anything:

| | |
|---|---|
| `user_context (persona_id, concept_label, qid, weight, last_seen, hit_count)` | table exists |
| `recordInteraction(personaId:conceptLabels:)` | **written, and called by nothing** |
| `contextBoost`, computed from `user_context` | wired through to the search route |
| `search_history` + `recordSearch` | written, and called by nothing |

⚠️ So a server-held interest profile is already built and one call site from being live. It is
also the wrong shape in every respect this note argues for: keyed by `concept_label` rather than
qid, a single mutable weight capped at 5.0, `hit_count` and `last_seen` instead of buckets, no
`kind`, no `entity_type`, and it accumulates **on the server** — which is the custody arrangement
`ConceptProfile` says was deliberately abandoned.

It should not be extended into this design. Deciding what to do with it — delete, or keep as the
receiving end of a client-derived summary — is open question 1.

**Nothing anywhere records reading, dwell, or objects.** `citation_edges` records citation, which
is the one rung of §3's ladder with a home.

---

## 9. Open questions

1. **What happens to `user_context` and `search_history`.** Live but unreachable code that
   implements a rejected design is worse than either deleting it or finishing it.
2. **Where the depth threshold sits**, given that depth is not comparable across branches.
3. **How dwell is measured** without becoming surveillance — and whether it is worth measuring at
   all before `cited` is instrumented and understood.
4. **Whether the profile is per-persona.** A person with several personas may intend them to have
   separate interests; `user_context` assumes per-persona and nothing has confirmed that is right.
5. **How location rides along.** It has the identical depth problem — a country is safe, a street
   address is not — and should almost certainly use the same envelope and the same threshold rule
   rather than inventing a second one.
