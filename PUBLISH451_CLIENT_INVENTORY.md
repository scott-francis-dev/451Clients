# Moving the clients to Publish451: inventory and decisions

**Status: for discussion, 2026-12-25. Nothing in the apps has changed.** The client library
(`Common/Signing/`: `Publish451Client`, `Publish451Publishing`) speaks every Publish451 route and is
tested live. No screen calls it yet. This document records what the screens do today, what
replaces each server call, and the decisions that are the owner's to make. Paths are relative to
this repo. "Live" means reachable from a screen the apps actually show.

## 1. The short version

- **Almost nothing that talks to S451 works today**, so there is little working behaviour to keep
  compatible with:
  - Every access-code lookup fails to decode. `fetchDocumentByAccessCode` decodes a
    `PendingDocument`, and S451 returns a different shape.
  - `SignDocumentView` posts to `/documents/:id/sign`, which has no `/api` prefix and so reaches
    no route.
  - The inbox passes `?signerDID=`, but S451 wants the DID in the path.
  - `/credentials/*`, three of the persona-search variants, `/uploads/retry` and
    `/api/concepts/*` exist on no server.
- **No screen opens a document.** Nothing fetches, decrypts and shows what a signer signs. One
  screen downloads a plaintext URL and shows only its byte count. A document viewer is new work,
  and it is the heart of Publish451's signing: Sign is offered only after the decrypted bytes
  match the hash.
- **There is no Decline, no push registration, and no email to signers.** There is no APNs code,
  no `aps-environment` or associated-domains entitlement, and no compose sheet.
- **Identity is the prerequisite.**
  - Personas are created on S451 (`/api/persona/canonicalize` then `/finalize`), and S451 mints
    the DID.
  - Publish451 checks every signature against a persona registered with it (`POST /api/personas`).
    No app does that yet.
  - The keys are already right: Secure Enclave ML-DSA-65 and ML-KEM-768
    (`SecureEnclaveKeyStore.swift:161`).
  - Publish451 finds personas only by DID. Choosing signers by name or handle has no route.
- **"Open signing" doesn't exist in Publish451.** In S451's consent forms, anyone with the code may
  sign. In Publish451 a code only finds a document, and only the roster may read or sign it.

## 2. What the apps show today

### Signator
| Flow | Where | Today | Publish451 path |
|---|---|---|---|
| **Action deck** in the agent overlay | `Agent451Overlay.swift:1246` → `SignatorActionDestination` (`SignatorCreateDeckView.swift:227`) | Entry to every create flow below. `SignatorCreateDeckView` itself is preview-only | — |
| **Sign a Document / Start from a Template** | `SendSigningFlowView`, `EnhancedSendSigningFlowView.swift:244`, `:501` | Pick a file or one of 4 template texts. Choose Private or Public. Add participants (friends, own personas, or a raw handle that is never resolved; free email field; roles Signator, Witness, Notary, Author). Upload to `/api/document/submit`, with a 6-row server-progress checklist over SSE. Ends on an alert. No code, no email. A participant with no DID uses **the email as the DID** (`:1264`) | `submit` (request) or `publish` (`world` / `named`) |
| **Consent / Assent form** | `ConsentFormFlowView`, `SignatorCreateDeckView.swift:505` | Title and rules text, fields each signer provides, custom questions. **No signers named.** Ends on a big code, a QR code `signator://consent?code=…` and a share link | **No equivalent** (open signing). §3, D2 |
| **Consent sign** (signer side) | `ConsentSignFlowView`, `:942` | Looks up by code as `"anonymous"` if there's no persona. Asks the questions one at a time, auto-fills name/email, signs the UTF-8 of `documentHash`, and sends answers **in plaintext**. No Decline | `resolve(code:)` → `open` → `sign(answers:)`; only the answers' hash reaches the server |
| **Milestone contract** | `MilestoneContractComposerView`, `:2917` | Milestones with payout. Party B and a verifier, found through `/api/persona/search` | `submit` with B and the verifier as signers; terms in sealed meta |
| **Milestone verdict** | `VerdictSigningView`, `:3466` | Verifier's signed complete or not-complete verdict, to A and B | `publish(.named)` to A and B |
| **Notarize a document** | `NotarizeDocumentFlowView`, `:1312` | Enter a code, fetch the signatures, verify them locally (keys from `/api/blocks?signator=`), record who appeared, issue a certificate and a journal entry | The notary must be on the roster to read it; the certificate is a new publish |
| **Sign and submit credentials** | `CredentialComposerView`, `:2358` | Signed statements (images stay on the device), published privately, shared by code and fingerprint | `publish(.named)` or an attestation |
| **Attest actions** (receipt, medical records, event) | `AttestationFlowView`, `:2731` | Signs a fixed statement **locally only** | Optionally `attest` |
| **For You** (to-sign feed) | `SignRequestsView`, `MainTabView.swift:407` | Pending items for every persona, plus a "Have a code?" field (7 characters, `XXX-XXXX`). Tab bar hidden; reached from the agent | `inbox(.toSign)` per persona |
| **Sign Document** | `SignDocumentView`, `MainTabView.swift:901` | Shows the DID and a Sign As picker, plus extra cards by `metadata["requestType"]` (publishing access, notarial, milestone). **Never shows the document.** Signs the hash string. No Decline | `open` → viewer → `sign` / `decline` |
| **Agent "that looks like a signing code"** | `Agent451Overlay.swift:1564` | Regex `XXX-XXXX` or 7 characters → consent flow | New code format |
| Link `signator://consent?code=` | `MainTabView.swift:133` | The only live document link | Decision D8 |

### thesis
- **Send for signing:** the same `SendSigningFlowView` (`thesis/ActionsTabView.swift:281`).
- **Browse Signed Documents:** `DocumentListView` → `AccessCodeEntryView` (number pad, 7 digits)
  → `RealDocumentSigningView`.
  - The view downloads `metadata["documentURL"]`, which S451 never sends, so it fails with
    "Document not loaded".
  - With nothing pending it falls back to hard-coded test rows.

### Local records
- **`InitiatedSigningStore`:** an index plus a copy of each sent document. Only its count is ever
  shown ("Requests sent").
- **Flow-specific stores:** notary journal, credential packages, milestone verdicts, verifier
  appointments, attestations.

## 3. Every other S451 call

| Area | Calls | Publish451 |
|---|---|---|
| Persona creation and lookup | `/api/persona/canonicalize`, `/finalize`, `GET /api/persona/:did`, `PATCH`, `DELETE` | `register()`, `persona()`. No edit or delete yet |
| Persona search by name or handle | `/api/persona/search` (+3 variants that exist nowhere) | **None.** Needed to choose signers |
| Email verification | `/api/verify-email` (+`/confirm`) | `/api/personas/me/email/start` and `/confirm` exist; the client library has no wrapper yet |
| Domains | `/api/persona/domain/delegate`, domain claim and verify | None (stage 3) |
| Institutions, VC issuance | `/api/institution/*`, `/api/vc/issue` | None |
| Proposals (proposed personas) | `/api/proposals*` | None |
| Third-party sign-in | `/api/auth/verify` (`ServiceSignInView`) | None |
| Ledger by signer | `/api/blocks?signator=` (hard-coded `blockchain.the451project.org`) | `/api/ledger/head` and `/blocks/:index` only; no per-signer query |
| Credentials | `https://api.451.info/credentials/*` | Already broken; nothing serves it |
| Search (thesis) | `/api/search/local` on S451 | Belongs to Server451 (`/v1/corpora/:corpus/search`); a different shape and server |
| Concept context (thesis) | `/api/concepts/context`, `/related` | Nothing serves it; the caller tolerates it |
| Upload progress | SSE `/api/progress/:id/stream` | None; uploads are presigned PUTs |

**Configuration:**
- `ServerConfig` handles S451 presets and has a settings screen.
- `Publish451Endpoint` reads `publish451URL`. Nothing sets it, so it falls back to localhost.

**Tests that become meaningless:** `wordsmatterTests/AttestationTests.swift` (S451's
`451-ATTEST-V2`). `SearchConceptRerankTests` decodes S451 search JSON.

## 4. Dead code (unreachable today)

Deleting this changes no behaviour:
- **Unreferenced:** `WalletAPI`, `SignerService*`, `DocumentSubmissionService`,
  `ServerConfiguration.swift`, `DeepLinkParser`.
- **Escrow and milestones:** `EscrowService` and `MilestoneService`, with their views.
- **Connections:** `ConnectionManager` and the colleagues views.
- **Upload:** `ProductionSSEClient.uploadDocumentWithProgress`, `uploadSignedPackage`,
  `SignatorUploadMetadata.uploadWithEmbeddedMetadata`.
- **Signator views:** `WelcomeFlowView`, which leaves `QRScannerView` with one remaining user;
  `InitiatedRequestDetailView`, with its fake Remind; `ReviewSheet`; `NotarizeEventFlowView`;
  `DocumentSigningDetailView`; `MultiPartySigningView`.
- **Never read:** `OneTimePersonaData` beyond its `requestID`. It carries SSN and address fields.
- **Not compiled:** a stray `PersonaResolver.swift` inside `Signator.xcodeproj`.

Once the moves are done, these become dead too: `Server451DocumentEnvelope`,
`Server451Attestation`, most of `DocumentSigningService`, `ProductionSSEClient` and
`ServerProgressMapper`.

## 5. Decisions

Each comes with a suggested default, to argue with.

**Identity: first, because everything else waits on it**

1. **Where personas live.**
   - (a) Register every persona on Publish451 as well as S451, for now.
   - (b) Move creation to Publish451 outright, with the DID minted on the device as request ids
     are.
   - (c) Keep S451 for identity and teach Publish451 to read it.

   *Suggested: (b). S451 is frozen, and its DID-before-key ordering is the bug the creation code
   warns about. Existing personas register once, on first use.*
2. **Choosing signers.** Publish451 finds personas only by DID.
   - Add a directory search on Publish451: by display name, by verified email hash, or by handle.
   - Or pick only from contacts and own personas.

   This needs a server route either way, unless signers are added by link or QR.
   > **Decided 2026-12-26 (1 and 2):** personas are created on the device. The device mints
   > the DID and checks that everything needed has been filled in before the persona can be
   > submitted. There are two kinds: *public*, which must meet the Bluesky import rules (lower
   > priority now), and *validated against an email domain*. Signers are chosen by DID, or by
   > the DID's label (the handle) standing in for it. There is no name search.
   > Publish451 work this implies:
   > - its persona record has no handle yet;
   > - it needs a create-only handle claim and a lookup by handle;
   > - a verified email has to yield the validated domain, which org audiences already wait on.
   >
   > **Refined later that day:** the handle is claimed in its own signed step after registering.
   > Of the two levels of domain validation, only DNS control is built now; email-domain
   > validation waits. A bare-domain handle also needs DNS proof. Built in Publish451 (uncommitted):
   > - `POST /api/personas/me/handle` and `GET /api/personas/handle/:handle`;
   > - `POST /api/personas/me/domains/{claim,verify}`;
   > - see Publish451 `Documentation/PLAN.md` stage 3.
   >
   > Later still: handles use the **email format**, `name@domain` (Bluesky-style DNS names dropped).
   > A domain's DNS owner hands out names under it; a verified inbox may later hold exactly its
   > address. Then (2026-12-27) a second kind for personas with no domain: **`name@@house`**, e.g.
   > `scott@@the.real.stuff`. The house is 1-8 words joined by single dots, one name and not a
   > hierarchy (`my.real.stuff` is unrelated); nobody owns a house; each handle is first come.
   > Its last word may not be two letters (country codes) or a familiar ending (`.com`, `.org`,
   > `.shop`, about fifty). Other real endings (`.deal`, `.house`) are allowed but should get a
   > warning that the name may look like a domain. The create screen takes both lists from
   > `GET /api/handles/rules` rather than keeping its own copy.
   > 451.info hands out no `@` names, so a single `@` always means a proved domain.
   >
   > Client consequences, for discussion:
   > - DomainClaimView's routes and signed message change.
   > - Its TXT record now holds `451-verify=<nonce>`, not a signature.
   > - Handles must arrive already in canonical form, as `name@domain` or `name@@house`; the
   >   create screen builds dotted names (`name.house.451.info`, `123-4567.451.info`) today.

3. **One server or two in settings.** Fold `publish451URL` into `ServerConfig` presets, or give it
   its own setting. *Suggested: one place, with S451 dropping out as screens move.*

**Signing and publishing**

4. **Open signing, the consent forms.**
   - (a) Drop it.
   - (b) The author names each signer, and a code only finds the request.
   - (c) A scanned code creates a persona, then asks the author to add it.
   - (d) Ask Publish451 for a real open-signing mode, a server design change. In the design notes
     it was "open signing carries the document key in the link fragment".

   The consent form is the flow most built around codes.
5. **Consent answers.** Only their hash reaches the server now. How does the author see them?
   - Sealed to the author as a file beside the signature (server work).
   - In the author's own email or share.
   - Not at all: the signer keeps them.
6. **Send for signing versus publish.** Map "Sign a Document" to `submit`, a 90-day request, and
   add a separate Publish action? Or map Private and Public to `publish(.named)` and
   `publish(.world)`? *Suggested: signing stays `submit`; Publish is its own action, `world` or
   `named`.*
7. **Signers without a persona** (the email field, raw handles). Require resolving to a registered
   persona before Send, or invite by email to create one first.
8. **Roles.** The client has Signator, Witness, Notary and Author; the server has participant,
   witness and verifier. Map them, add a notary role on the server, or turn non-signing
   recipients into `readers` (publish only).
9. **Access codes.** Mint one for every publish or request, on demand, or only when the author
   asks (prints or shares)? *Suggested: on demand, from the sent document's screen.*
10. **New controls.** Expose the deadline (up to 90 days), and for `world` documents a title,
    description and concept tags.

**Signer side**

11. **Document viewer.** Inline PDF, image and text; Quick Look; or metadata only. Keep Sign
    disabled until `open` has checked the hash (the design says yes).
12. **Decline.** Where it sits, and a confirmation, since it's final.
13. **Code entry.** One place or several (feed field, agent, a dedicated sheet). Letters now, so
    the number pad goes. Keep `AccessCodeEntryView` or fold it into the agent.
14. **Links.** The universal link `https://sign.451.info/r/<id>` (needs associated domains and an
    AASA file on that host), `signator://sign?doc=`, or both. Retire `signator://consent?code=`.
15. **Several personas.** Merge their inboxes or show the active one; keep the Sign As picker or
    take the signer from the roster.

**Notifications and records**

16. **Telling signers.** The design calls for push plus an email from the author's own account.
    Today there's neither. Add the APNs entitlement and registration (per device or per persona;
    when to ask permission) and a compose sheet after Send.
17. **Progress.** Replace the server-progress checklist with per-file upload progress, or a
    spinner.
18. **Sent items.** Use `inbox(.sent)` as the record, with `InitiatedSigningStore` as a cache or
    deleted. Revive or delete `InitiatedRequestDetailView`.

**The special flows**

19. **Milestones, verdicts, notarizing, credentials, local attestations.** Port each, re-scope it,
    or retire it. In particular, does a notary or verifier get read access by being named a
    reader, and does a credential become a `world` publish so anyone with its code can check it?
20. **`requestType` cards** (publishing access, notarial, milestone). Carry them as sealed meta, or
    drop them.

**Everything with no Publish451 home**

21. **Domains, institutions and VC issuance, proposals, third-party sign-in, the per-signer ledger
    query, credentials.** Build each on Publish451, keep it on S451 for now, or retire it.
22. **thesis.** Keep a signer screen there at all, or leave signing to Signator. Point thesis search
    at Server451, which is a separate job.
23. **Dead code (§4).** Delete it before the moves, so the moves are smaller.
