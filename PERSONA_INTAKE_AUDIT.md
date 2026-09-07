# Persona intake: field audit

**Status:** analysis only — no code changed.
**Subject:** `Signator/Signator/PersonaCreationView.swift` (3,398 lines), plus the models it writes
(`Common/Models/Persona.swift`, `Common/Models/PersonaProfile.swift`).
**Question asked:** of everything we make a person fill in before they have an identity, what is
actually load-bearing?

**Answer: 35 user-facing inputs. 4 need to be asked at creation. 8 should not exist in the UI at
all. 23 should be collected later, at the moment something actually needs them.**

The method was not judgement — it was grepping for *read sites*. A field that nothing reads outside
the form that collects it is a field nobody needs to fill.

---

## 1. The three buckets

### Bucket A — machine-derived or server-asserted. Remove from the UI. (8)

These are currently typed or toggled by the user and should never be.

| Field | Line | Why it must go |
|---|---|---|
| `profileVerified` | 1549 | **Self-asserted trust.** `Toggle("Verified", isOn: $profileVerified)` flows to `verified:` in the payload (1868). The user marks themselves verified. |
| `profileBackgroundValidated` | 1552 | Same shape — a toggle that asserts a background check happened (1871). |
| `profileValidatedDomains` | 1553 | A server assertion about proven domains, typed by hand. 0 read sites anywhere. |
| `profileRequestedDnsChallenge` | 378 | Server-issued challenge nonce. 0 read sites. Cannot be user-authored. |
| `profileHash` | 1555 | A content hash. Computed, by definition. 0 read sites. |
| `profileType` | 1554 | 0 read sites. No consumer, no documented vocabulary. |
| `profileMetadataJSON` | 1556 | Raw JSON merged into `publicMetadata` (1832). A developer escape hatch in a consumer flow. |
| `didInput` | 355 | Not raw input — it's the handle seed. Auto-suggestion already exists (`lastAutoSuggestedDID`, `didManuallyEdited`). Should be **derived and ratified**, not typed. |

Also already correctly derived, listed for completeness — leave alone: `DID` (`generateFullDID()`),
`publicKeyBase64` (Secure Enclave), `controller`, `createdAt`, `verificationMethod`.
`storageEndpoints` and `resourceFolders` are always passed `nil` (1875-6) and have **0 read sites** —
dead weight in the model.

> ⚠️ The first three rows are the finding I'd act on regardless of any AI work. Even if the server
> overrides these on write, a client that offers "mark yourself verified" is wrong on its face.
> **Worth confirming what the server does with `verified` / `backgroundValidated` on create.**

**DONE 2026-09-07.** All eight removed from the UI, and the payload now sends `nil` for each.
Two things the audit did not know when it was written:

1. **The server does not override them.** `PersonaController.finalizePersonaCreation` passes
   `verified: input.verified` and `backgroundValidated: input.backgroundValidated` straight into
   the profile, and `verificationStatus` is rendered from it. So the toggle was not cosmetic — it
   set the value of record. Removing it from the client is necessary and **not sufficient**: the
   endpoint still accepts both from anything that calls it, and should ignore them on create.
   That is a server change, not made here.
2. **There was a second door.** `CreateProposalForClientView.swift` had the same
   `Toggle("Verified")`, plus `Toggle("Background Validated")` and a free-text
   `Validated Domains` field — asserting verification about **somebody else's** persona. Removed
   too, along with `requestedDnsChallenge`. Only `Requested Domain` survives there, because
   *asking* for a domain is a claim you then have to prove; declaring the proof already happened
   is not.

`validatedDomains` is recomputed server-side on finalize regardless, so nothing was lost by
dropping the field. `parseCommaSeparated` and `parseMetadataJSON` in `PersonaCreationView` had no
remaining callers and were removed with it.

`didInput` is left alone. It is listed above as Bucket A, but Bucket B needs **handle
confirmation** at creation, and that field is the UI for it. Deriving-and-ratifying is a design
change, not a deletion.

### Bucket B — genuinely needed at creation. (4)

| Field | Why it survives |
|---|---|
| `name` | The name that goes on the work. |
| `publishingHouse` *(or `customDomain`)* | The other half of the handle. Optional in principle. |
| `isPublicPersona` | Consequential and irreversible-ish: drives Secure Enclave **biometrics** (1746), `backgroundCheckRequired` (1857), and whether private identity is required at all (`segmentIsRequired`, 954). |
| **handle confirmation** | Derived from the two above via `normalizedDID` → `fullHandle` (704-742). Not typed — but **permanent**, so it must be explicitly ratified. |

`selectedPurpose` should be **inferred, not asked**. It's a 4-way screen up front today, but all it
actually drives is `relevantCredentials(for:)` — and credentials are Bucket C. Keep the enum as
internal structure; delete the screen.

### Bucket C — defer to the point of need. (23)

**Private identity (9): `givenName`, `aliases`, `privateEmail`, `socialSecurityNumber`, `street`,
`city`, `stateRegion`, `postalCode`, `country`**

This is the strongest result in the audit, and it isn't a matter of taste. The *only* consumer of
`PrivatePersonaData` is `DocumentSigningWithPrivateData.swift:150-200` — **template placeholder
substitution at signing time**:

```
{{PRIVATE.GIVEN_NAME}}  {{PRIVATE.ALIASES}}  {{PRIVATE.EMAIL}}  {{PRIVATE.SSN}}
{{PRIVATE.ADDRESS.STREET|CITY|STATE|ZIP|COUNTRY|FULL}}
```

So the correct collection time is **when a document containing that placeholder is signed** — and the
correct set is **exactly the placeholders that document contains**. Parse the template, ask for what
it references, nothing more. A person who never signs a document with `{{PRIVATE.SSN}}` in it should
never be asked for a Social Security number. Today we ask everyone, up front, before they have done
anything at all. That is a standing liability with no corresponding use.

**Credentials (4): `emailVerification`, `orcid`, `barLicense`, `bondingInsurance`**

These are *flows*, not fields, and `CredentialStatus` already models the lifecycle
(`notStarted → pending → verified`). None of them can complete at creation time anyway — email
verification is asynchronous, ORCID is an OAuth round-trip. Collecting them here can only ever
produce `notStarted`.

**Public decoration (10): `publicEmail`, `publicAffiliations`, `socialMediaLinks`,
`profileDisplayName`, `profileDisplayPublisher`, `profileStreet`, `profileCity`, `profileStateRegion`,
`profilePostalCode`, `profileCountry`**

Consumers are directory display (`ColleaguesView.swift:829-839`, `MainTabView.swift:229`) and the
`{{PUBLIC.*}}` placeholders. This is profile decoration — it belongs in profile editing, which
already exists in four separate views. Note `profileDisplayName`/`profileDisplayPublisher` are pure
overrides that fall back to `name`/`publishingHouse` anyway (1804-05): redundant at creation by
construction.

**Domain proof (1): `profileRequestedDomain`** — the front of a DNS verification flow. Deferrable.

---

## 2. Two structural findings

**Ten address fields in one form.** `street/city/stateRegion/postalCode/country` (private, 393-397)
and `profileStreet/City/StateRegion/PostalCode/Country` (public, 384-388) are two independent
five-field blocks. Under Bucket C both defer, to different triggers — but they should also share one
address component instead of two hand-rolled copies.

**thesis already proved the small version works.** `thesis/PersonaCreationView.swift` is 681 lines
and collects **9** fields against Signator's 35 — same models, same server. The large field set is
not load-bearing; it accumulated. Per `COMMON_MIGRATION_PLAN.md`, these converge onto one view
anyway, and converging *up* to 35 fields would be the wrong direction.

---

## 3. What this means for the conversational interface

The audit does most of the work before any model is involved:

- The AI has to extract **two strings and one boolean** from an opening sentence, then present a
  handle for confirmation. "I'm Sara, I write history books under Silver Publishing" covers all of
  it. That is comfortably within what an on-device `@Generable` extraction does reliably.
- Everything scary — SSN, addresses, legal identity — leaves onboarding entirely. It reappears
  attached to a specific document, where the reason for asking is visible and the person has context.
  That's a better answer to "the encryption stuff seems scary" than any amount of explanatory copy.
- The `requiresPersona` gate in `Common/Persona/PersonaRequirement.swift` is already exactly this
  pattern. Bucket C is mostly a request to generalize it: `requiresCredential(.orcid)`,
  `requiresPrivateFields(template.placeholders)`.

---

## 4. Suggested order

1. ~~**Delete Bucket A from the UI**~~ **Done 2026-09-07** — see §1. Eight fields from
   `PersonaCreationView` and four more from `CreateProposalForClientView`, which had the same
   hole pointed at other people's personas. Both targets build.

   > The client no longer *offers* self-asserted verification. The hole is not closed until the
   > server stops accepting `verified` / `backgroundValidated` from the caller on create.
2. **Land the `Common/` consolidation** (per `COMMON_MIGRATION_PLAN.md`) so this is done once rather
   than three times.
3. **Move Bucket C behind gates** — private data keyed off template placeholders, credentials behind
   `requiresCredential`. This is where the 3,398 lines actually collapse.
4. **Then** the conversational layer, over the 4 remaining fields.

Steps 1-3 are worth doing on their own merits. Step 4 gets much easier for having done them.
