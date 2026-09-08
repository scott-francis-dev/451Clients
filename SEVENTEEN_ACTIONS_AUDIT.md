# The seventeen actions against the server that actually runs

**Written 2026-08-28/31.** Audited `SignatorActions.all` (17 actions, `SignatorCreateDeckView.swift:67`)
against S451 as deployed on the closet Mac mini. Written down because it existed only in a
conversation, which is how `CLIENT_ENDPOINT_GAPS.md` says the last list got lost.

Findings are marked **VERIFIED** (checked against the running system) or **READ** (concluded from
source, not yet exercised). One important question is still **OPEN** — see §5.

---

## 0. How to get to the server

```bash
ssh -i ~/.ssh/id_ed25519 -o IdentitiesOnly=yes 451p@192.168.0.200
```

- **`mini.local` is NOT the server.** That name resolves to the *dev laptop* (`Mac16,10`). The
  closet box is `Macmini9,1` — the M1 — and answers to `thing0.local` / `192.168.0.200`. Bonjour
  advertises both as `_ssh._tcp`, so `ssh mini.local` loops back to the laptop and denies you.
- `IdentitiesOnly=yes` is required: the agent holds no identities and ssh otherwise offers the
  wrong key first.
- Repo lives at `~/Projects/S451`, branch `master`. Production `:8880`, explore `:8883`
  (wiped every 4h, safe to write to), explorer UI `:4511`.
- Deploy with `Scripts/deploy.sh` **only**. Never `swift build` then restart by hand.

## 1. What was done on 2026-08-28

- **`5348285`** — committed the working tree on the mini. 17 files (13 modified, 4 new, incl.
  `DocumentConsentStorage.swift` and `PersonaKeyResolution.swift`, which existed nowhere else).
  Production had been running uncommitted code built 2026-08-27 09:00.
- **Binary snapshot** — the running binary is preserved at
  `~/Library/Application Support/S451/deploy-backups/S451-RUNNING-20260827-090054-known-good`.
  Byte-identical (`23b74149…`), signature intact, satisfies its designated requirement, so it
  passes `deploy.sh`'s own `is_properly_signed` gate. This matters because `deploy.sh` rolls back
  *binaries*, and the newest existing backup was the pre-deploy one, not the one serving.

Nothing was pushed. Nothing was rebuilt.

## 2. The fork, explained — VERIFIED

It is not a branching strategy. It is **two machines that stopped talking on 2026-08-20**.

| | |
|---|---|
| Fork point | `6c6adec`, 2026-08-20 07:11, authored on `mini.local` (laptop) |
| Laptop side | `99a9324`, 2026-08-20 16:08, authored on `mini.local`, pushed to `origin/master`. **One commit, then nothing.** |
| Mini side | 22 commits, 2026-08-22 → 2026-08-26, all authored `451p@thing0.local`, never fetched the laptop's commit |

`main` is a dead name — last touched 2026-08-06 at `3d8553e`, and `master` is a strict descendant
of it. Not a fork, just an abandoned label.

**The orphan commit is unintegrated design, not missing behaviour.** `99a9324` adds
`DocumentIdentity.swift` (canonical UUID form + shard paths), its tests, a fixture, and a design
doc — 426 insertions, no deletions. `DocumentIdentity` is referenced **only by its own test file**;
nothing in `Sources/` calls it. The mini has no shard-path logic at all and keys objects flat as
`documents/<documentId>/…`.

So leaving it unmerged costs nothing today. It is a contract written for the Extractor and future
clients that was never wired in — the exact shape `CLAUDE.md` warns about ("a function that exists
and is never called"). Decide whether to adopt or drop it on its own merits, not as merge hygiene.

## 3. THE BLOCKER: six flows publish down a path the server does not parse

This is the single finding that explains why the newest actions cannot work.

**VERIFIED.** `POST /api/document/submit` (`routes.swift:517`) reads the **entire request body as
the document bytes**:

```swift
guard var buffer = req.body.data else { … }
let documentData = buffer.readData(length: size)
…
let metadata: [String: String] = [:]      // hard-coded empty
let originalFilename: String? = nil       // hard-coded nil
```

Everything the submitter declares must arrive **embedded in the document bytes** (the controller
runs with `enableMetadataExtraction: true`) or in headers (`X-Author-DID`, `X-Submitter-DID`).
There is no multipart parsing.

**But every new deck flow sends multipart** (`useEmbeddedMetadata: false`), which
`DocumentSigningService.uploadDocument` itself labels `⚠️ LEGACY … (deprecated)`:

| Callsite | Action(s) affected | Filename |
|---|---|---|
| `SignatorCreateDeckView.swift:843` | **consent** | `consent-form.txt` |
| `SignatorCreateDeckView.swift:1645` | **notarize** | `notarial-certificate.txt` |
| `SignatorCreateDeckView.swift:2523` | **credentials** (seal) | `credential-package.txt` |
| `SignatorCreateDeckView.swift:3115` | **milestone** | `milestone-contract.txt` |
| `SignatorCreateDeckView.swift:3556` | **thirdparty** (verdicts) | `milestone-verdict.txt` |
| `DomainDelegationView.swift:724` | domain delegation | `publishing-access-request.json` |

The one flow that works — `EnhancedSendSigningFlowView.swift:1165` (**signdoc**, **template**) —
uses `useEmbeddedMetadata: true`.

> **CORRECTION, 2026-09-08.** "The one flow that works" was too generous. `useEmbeddedMetadata:
> true` is necessary but not sufficient: what actually decides it is the *document format*, and
> only one format currently survives the server's extractor.
>
> | Picked document | Client branch | Result |
> |---|---|---|
> | `.json` | `embedIntoJSON` | **works** — since the `@metadata` → `metadata` fix (`3c628f2`) |
> | `.pdf` | `embedIntoPDF` (XMP) | **broken** — verified, see below |
> | `.txt` / `.md` | `embedIntoText` | **broken** — the server has no text branch (§5) |
> | `.jpg/.png/.gif` | `wrapWithMetadata` | **broken** — the `451M` wrapper destroys the image magic, so `determineFileType` returns `.unknown` and throws |
> | anything else | `wrapWithMetadata` | **broken** — same wrapper |
>
> And `signdoc`'s *inline text* path passes `suggestedFilename: "document.txt"`
> (`EnhancedSendSigningFlowView.swift:775`), so typing a document in the app takes the broken
> text branch. In practice signdoc works only when the user picks a `.json` file, which is not
> a thing people sign.
>
> **The PDF case is proven, not inferred.** A blank PDF run through `embedIntoPDF` verbatim and
> posted to explore returns `400 missing accessrights` — while the bytes demonstrably contain
> both `xpacket` and `dc451:metadata`. The cause is on the server:
> `MetadataExtractor.XMPParserDelegate` stores `metadata[elementName] = <text>`, so
> `<dc451:metadata>` arrives as an unparsed **JSON string** and the five required keys
> (`documentId`, `version`, `authorDIDs`, `documentPublicKey`, `personaPublicKeys`) never
> materialise. `extractAndReturnMetadata` throws, `DocumentController` swallows it with `try?`,
> and it surfaces as the same misleading missing-`accessrights` 400 as everything else.
>
> The fix is the exact mirror of the `@metadata` one and belongs on the server: when an XMP
> element's text parses as a JSON object, merge that object rather than storing the string.
> Not made — it needs a deploy, and deploys need the signing keychain.

**Empirically confirmed** against explore `:8883` with a multipart body built exactly as the client
builds it:

```
POST /api/document/submit  →  400
{"error":true,
 "reason":"Missing required document metadata: accessrights
           (document metadata must declare accessrights as \"public\" or \"private\")",
 "code":"request.invalid","retry":"fix_request"}
```

It fails at the first gate. The metadata part is never read, so `accessrights` is absent.

Three consequences beyond the 400, if the gate were passed:

1. **`signingPolicy` never arrives** → every consent form is a *roster* document → no access code
   is minted, `openToSigners` is false, and any stranger's `request-challenge` is refused.
2. **Party lists never arrive** → `verifiers` / `participants` are empty → a milestone contract
   publishes with `requiredSignatures: 1` and completes the moment its author signs. This is the
   exact bug the server fixed on 2026-08-27; the client cannot reach the fix.
3. **The document hash would cover the multipart envelope**, including a random per-upload
   `Boundary-<UUID>`. In a system whose product is attested signatures, the same document
   published twice would hash differently for reasons unrelated to its content.

## 4. Second, independent naming bug — READ

Even once the transport is fixed, the consent flow still won't open:

- Client sends `metadata.customFields["openSigning"] = "true"` (`SignatorCreateDeckView.swift:828`)
- Server reads `fullMetadata["signingPolicy"]?.lowercased() == "open"`
  (`DocumentController.swift:1664`)

Different key, different value vocabulary. The client already has the symptom wired up as an error
string — *"Published, but the server did not mint an access code — signers can't reach it by code
yet."* — which is precisely what fires. Someone diagnosed the effect without finding the cause.

Server also reads the requested code as `fullMetadata["accessCode"]`
(`DocumentController.swift:1920`), and `accessrights` must be declared explicitly — there is no
default.

## 5. OPEN QUESTION — decides how big the fix is

**Does the server's `extractFromText` parse the marker the client writes?**

The client's plain-text embedding (`DocumentMetadataEmbedding.swift:176-195`) wraps JSON as:

```
/* 451 Document Metadata
{…json…}
End Metadata */

<original text>
```

**ANSWERED 2026-09-04 — VERIFIED. Neither branch. There is no text branch at all.**

The premise of the question was wrong. `extractFromText` **does not exist** — not in
`Sources/S451/Helpers/MetadataExtractor.swift`, not anywhere in `Sources/`. Nor do the strings
`451 Document Metadata` or `End Metadata` appear anywhere on the server.

What is actually there:

- `FileType` (`MetadataExtractor.swift:28`) has exactly four cases: `json`, `pdf`, `image`,
  `unknown`. No `txt`, no `md`.
- `determineFileType` sniffs **bytes only**, never the filename: leading `{` → `.json`; `%PDF-` →
  `.pdf`; JPEG/PNG/GIF/TIFF magic → `.image`; **everything else → `.unknown`**.
- `extractMetadata` throws on `.unknown` — *"Unsupported file type"*, code 1003.

The client's plain-text embedding starts with `/*`, so it lands in `.unknown` and throws. **The
"largely flip a flag" branch does not exist.** Confirmed empirically against explore `:8883` with a
body carrying the client's exact marker and every required key:

```
POST /api/document/submit  (Content-Type: text/plain)  →  400
{"reason":"Missing required document metadata: accessrights …"}
```

Same 400 as multipart. Flipping `useEmbeddedMetadata` to `true` at the six callsites changes
nothing.

### So these flows must publish JSON. But `.json` is not a one-line switch either.

Three further mismatches, each of which independently fails the request:

1. **Wrong top-level key.** `extractJsonMetadata` (`MetadataExtractor.swift:154`) reads
   `document["metadata"]`. The client's `embedIntoJSON`
   (`DocumentMetadataEmbedding.swift:145`) writes **`json["@metadata"]`**. Different key.
2. **`personaPublicKeys` must be an array, not a dictionary.** `flattenMetadata` explodes nested
   dicts into dotted keys (`personaPublicKeys.did:451:x`) and **deletes the parent key**, so a
   dict-valued `personaPublicKeys` fails the required-key check at
   `extractAndReturnMetadata`. An array survives flattening.
3. **`accessrights` must sit inside that `metadata` block** — there is still no default (§4).

Required keys, all inside `metadata`: `documentId`, `version`, `authorDIDs`, `documentPublicKey`,
`personaPublicKeys` — plus `accessrights`.

**Verified-good shape** (reaches the business logic — fails only on the fake DID, which is the
correct next gate):

```json
{"metadata":{"accessrights":"public","authorDIDs":["did:451:…"],
 "documentId":"<uuid>","documentPublicKey":"<key>","personaPublicKeys":["<key>"],
 "signingPolicy":"open","version":"1.0"},
 "content":"…"}
```
```
→ 403 {"reason":"Unauthorized: Document names author 'did:451:test' but no such persona is
   registered on-chain."}
```

### Why nobody found this: the server misreports the cause

`DocumentController.swift:1290` calls `extractMetadata` with **`try?`**. Every extraction
failure — unsupported file type, missing `metadata` block, flattened-away `personaPublicKeys` —
collapses to `extractedMetadata = nil`, and the request then dies at the *next* gate with
*"Missing required document metadata: accessrights"* regardless of what actually broke. The error
names the last checkpoint, not the failure. Worth fixing on the server side so the next person
gets a true error, but that is a server change, not a client one.

**Consequence for §3/§8:** the fix is not a flag flip. Each of the six callsites has to build and
send a JSON body in the shape above, and the §4 key renames fold into that same edit rather than
being a separate step.

## 6. Three actions that never reach the server at all — VERIFIED

`AttestationFlowView` (`SignatorCreateDeckView.swift:2696-2869`) contains **no network calls**. It
writes to `AttestationStore` → `attestations.json` in the app's Documents directory.

It is the `.attest` route, which backs **three of the seventeen**:

- `valuable` — Acknowledge Receipt of Valuable
- `medrecords` — Acknowledge Receipt of Medical Records
- `event` — Acknowledge that an Event Occurred

Each presents an `attestationStatement` the persona "signs". Nothing is published, nothing is
hashed onto the chain, nothing is verifiable by anyone else. A receipt that exists only on the
phone of the person who issued it is not evidence.

This is a product decision, not a bug to silently fix: either these publish a typed block (the
server now has `.documentSignature` and `CodableData` cases for exactly this shape), or the UI
should stop implying a signature was recorded.

## 7. Endpoint diff — client vs the 128 routes the server serves

Method: extracted client path fragments across `Common/`, `Signator/`, `thesis/`, `451Core/` with
multi-pattern matching; compared against `Scripts/testbed/routes.json` (129 registrations, 128
unique, confirmed current via `generate-routes-manifest.py --check`).

30 matched. 17 unmatched, all previously known or benign:

| Unmatched | Verdict |
|---|---|
| `/api/escrow/*` (5) | Dead — `EscrowStatusView` never presented |
| `/api/milestones/*` (3) | Dead — `MilestoneTimelineView` never presented. **The deck's milestone flows do NOT use `MilestoneService`** — they use local stores, so actions 14/15 are unaffected by this |
| `/api/persona/search-{after-creation,exact,direct}` | Dead — no callers, all swallow errors and return `[]` |
| `/api/connections/{request,pending}` | Test file only; colleague graph is local-only |
| `/api/document/draft`, `/api/document/draft/{id}/content` | `ProductionSSEClient` — **not in `CLIENT_ENDPOINT_GAPS.md`; unclassified, worth a look** |
| `/api/persona/uploads/retry` | Should be **deleted**, per gaps doc — publishing is all-or-nothing since 2026-08-25, so there is no partial state to retry |
| `/api/thing` | Mock in `MockURLProtocol.swift` |

Things confirmed **fine** that looked suspect:

- `/api/blocks?signator=` — real. `BlockchainController.getBlocksBySignator` reads the query param;
  the route manifest just doesn't extract controller-level query params. Used by **notarize** and
  **validatecreds**.
- **Domain claim `claimId` → `claimToken`** — already handled. `DomainClaimView.swift:334` sends
  `claimToken`. That gap is closed.
- `/api/progress/{taskId}/status` and `/stream`, `/api/institution/request`, `/api/vc/issue`,
  `/api/verify-email{,/confirm}` — all present.

Minor: `fetchDocumentByAccessCode` (`DocumentSigningService.swift:1073`) still appends
`?signerDID=`. Harmless — Vapor ignores it — but the gaps doc says drop it, because resolution
does not depend on who is asking and the parameter implies it does.

## 8. Suggested order of work

1. ~~**Answer §5.**~~ **Done 2026-09-04** — see §5. There is no text branch; these flows must
   publish JSON, and the client's `@metadata` key and dict-valued `personaPublicKeys` are both
   wrong for it.
2. ~~**Fix the transport**~~ **Done 2026-09-07** (`3c628f2`). All six callsites publish JSON
   through `Common/Services/Server451DocumentEnvelope.swift`, which builds the §5 shape.
   `embedIntoJSON`'s `@metadata` → `metadata` fixed centrally.
3. ~~**Rename the keys**~~ **Done 2026-09-07**, folded into step 2 as predicted — `signingPolicy:
   "open"`, explicit `accessrights`, `participants` / `verifiers` as real arrays.

   > **Verified end-to-end 2026-09-07** against explore `:8883` with real registered personas —
   > `Scripts/envelope-contract-test.mjs`, 10/10. An access code is minted and resolves, a
   > stranger on no roster is accepted for signing, the author lands `verified` rather than
   > owing a signature on their own document, and a milestone contract reports
   > `requiredSignatures: 3` with both the named party and the verifier pending.
   >
   > **The fifth mismatch, which only publishing found.** Reading the server source caught four
   > disagreements. It did not catch that `metadata.submitterSignature` is *required* — without
   > it every publish is `403 "Missing metadata.submitterSignature; the document must be signed
   > by its claimed author … so authorship is accountable."` The envelope now signs, computing
   > the digest exactly as `canonicalSubmitterDigest` recomputes it: blank the field, sort keys
   > over the whole envelope, unescape `\/`, SHA-256, then sign
   > `451-SUBMIT:<did>:<accessrights>:<digest>`. This is also what makes the author's own row
   > verified. Corrected in `4e15a9b`.
   >
   > Also settled: `accessrights: "private"` publishes fine from a persona with no verified
   > domain. The comment in S451's `consent-flow-test.mjs` saying private needs a domain- or
   > email-verified persona is stale — it predates the audience-gate fix.
   >
   > One product question was decided by default and is worth revisiting: notarial certificates
   > and milestone verdicts list their recipients as `participants`, so they reach the To Sign
   > feed the existing UI is built around — which also means both read as incomplete until
   > acknowledged. The `witnesses` list delivers without requiring a signature, but never
   > surfaces the document as signable.
4. **Decide §6** — publish attestations or stop claiming them.
5. Delete the dead services (§7) so the next person doesn't rediscover them as server asks.
6. Classify `/api/document/draft`.

Rules to hold while doing it: the server keeps no state (sign it and hand it to the client;
`sha256(code)` never the code); publishing is all-or-nothing; and don't touch the working
`signdoc` / `template` path, which is the only flow currently reaching the server correctly.
