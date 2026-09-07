#!/usr/bin/env node
//
// Proves that what Server451DocumentEnvelope.make() emits is what the server accepts.
//
//   node Scripts/envelope-contract-test.mjs --base http://127.0.0.1:8883
//
// Run it from the mini, against explore (`:8883`, wiped every 4h). Never production.
//
// Why this exists: the client and server disagreed about this envelope in five separate ways
// at once, and every disagreement surfaced as the same misleading 400 "missing accessrights",
// because DocumentController swallows extraction errors with `try?` and dies at the next gate.
// Reading the server source found four of the five. Only publishing a real document with a
// real persona found the fifth — the required `metadata.submitterSignature`.
//
// So: this asserts the contract from the outside, in the shape the Swift envelope builds.
// If someone changes either side, this fails instead of the flow silently going quiet.
//
// It mirrors the persona recipe in S451's own Scripts/consent-flow-test.mjs, which is the
// reference for how a 451 persona is created and how Foundation canonicalises JSON.

import { createSign, createHash, generateKeyPairSync, randomUUID } from 'node:crypto'

function arg(name, fallback) {
  const i = process.argv.indexOf(`--${name}`)
  return i > -1 && process.argv[i + 1] ? process.argv[i + 1] : fallback
}
const base = arg('base', 'http://127.0.0.1:8883').replace(/\/+$/, '')

// Foundation escapes "/" as "\/" and the server canonicalises the same way, so a persona
// profile containing a handle diverges unless this does too.
const jstr = s => JSON.stringify(s).replace(/\//g, '\\/')

// Foundation's `.sortedKeys` sorts keys CASE-INSENSITIVELY, not by ASCII code unit. So:
//
//   ascii       requestType, requestedLabel, requesterDID
//   Foundation  requestedLabel, requesterDID, requestType
//
// Both the Swift envelope and the server's canonicalSubmitterDigest go through Foundation, so
// they agree with each other. A test that uses JavaScript's default .sort() does not, and
// produces a digest the server rejects as "Author signature does not verify" — which reads
// like a key problem and is really a key-ordering problem.
//
// It only bites when two keys differ solely by case at the deciding character. The publishing
// access request is the flow that trips it: requestType / requestedLabel / requesterDID.
const foundationOrder = keys => [...keys].sort((a, b) => {
  const la = a.toLowerCase(), lb = b.toLowerCase()
  return la < lb ? -1 : la > lb ? 1 : (a < b ? -1 : a > b ? 1 : 0)
})

const canonicalJson = v =>
  Array.isArray(v) ? '[' + v.map(canonicalJson).join(',') + ']'
  : (v && typeof v === 'object')
    ? '{' + foundationOrder(Object.keys(v).filter(k => v[k] !== undefined && v[k] !== null))
        .map(k => jstr(k) + ':' + canonicalJson(v[k])).join(',') + '}'
  : typeof v === 'string' ? jstr(v) : JSON.stringify(v)

// The submitter digest's preimage. JSON.stringify does not escape slashes, which matches the
// server's unescaping step in canonicalSubmitterDigest.
const foundationJson = v =>
  Array.isArray(v) ? '[' + v.map(foundationJson).join(',') + ']'
  : (v && typeof v === 'object')
    ? '{' + foundationOrder(Object.keys(v))
        .map(k => JSON.stringify(k) + ':' + foundationJson(v[k])).join(',') + '}'
  : JSON.stringify(v)

let fails = 0
const check = (label, ok, detail) => {
  console.log(`${ok ? '  ok  ' : '  FAIL'} ${label}${ok || !detail ? '' : `\n        ${detail}`}`)
  if (!ok) fails++
  return ok
}
function die(m) { console.error(m); process.exit(1) }

function newIdentity(label) {
  const { publicKey, privateKey } = generateKeyPairSync('ec', { namedCurve: 'prime256v1' })
  const jwk = publicKey.export({ format: 'jwk' })
  const x963 = Buffer.concat([
    Buffer.from([0x04]),
    Buffer.from(jwk.x, 'base64url'),
    Buffer.from(jwk.y, 'base64url'),
  ]).toString('base64')
  const fp = createHash('sha256').update(Buffer.from(x963, 'base64')).digest('hex')
  return {
    label,
    privateKeyPem: privateKey.export({ type: 'pkcs8', format: 'pem' }),
    publicKeyX963: x963,
    did: `did:451:${fp.slice(0, 16)}`,
    handle: `env-${label}-${fp.slice(0, 8)}.451.info`,
  }
}

const signB64 = (id, bytes) =>
  createSign('sha256').update(bytes).sign({ key: id.privateKeyPem, dsaEncoding: 'der' }).toString('base64')

async function createPersona(id) {
  const body = {
    did: id.did, name: `Env ${id.label}`, handle: id.handle,
    displayName: `Env ${id.label}`, isPublic: true,
    attributes: { publicKey: id.publicKeyX963 },
  }
  let r = await fetch(`${base}/api/persona/canonicalize`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(body),
  })
  if (!r.ok) die(`canonicalize ${id.label}: ${r.status} ${(await r.text()).slice(0, 200)}`)
  const canon = await r.json()
  const profile = { ...(canon.profile ?? canon) }
  profile.signature = signB64(id, Buffer.from(canonicalJson({ ...profile, signature: undefined }), 'utf8'))
  r = await fetch(`${base}/api/persona/finalize`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ profile, nonce: canon.nonce }),
  })
  if (!r.ok) die(`finalize ${id.label}: ${r.status} ${(await r.text()).slice(0, 200)}`)
  return id
}

// Mirrors Server451DocumentEnvelope.make(). Keep the two in step — that is the point.
function envelope(author, access, extraMeta, content) {
  const doc = {
    content,
    metadata: {
      accessrights: access,
      authorDIDs: [author.did],
      documentId: randomUUID(),
      documentPublicKey: [author.publicKeyX963],
      personaPublicKeys: [author.publicKeyX963],
      version: '1.0',
      ...extraMeta,
      submitterSignature: '',
    },
  }
  // Exactly how the server recomputes it in DocumentController.canonicalSubmitterDigest:
  // blank the signature, sort keys over the whole envelope in Foundation's order, hash.
  const digest = createHash('sha256').update(Buffer.from(foundationJson(doc), 'utf8')).digest('hex')
  doc.metadata.submitterSignature =
    signB64(author, Buffer.from(`451-SUBMIT:${author.did}:${access}:${digest}`, 'utf8'))
  return doc
}

async function publish(author, doc, filename) {
  const r = await fetch(`${base}/api/document/submit`, {
    method: 'POST',
    headers: {
      'content-type': 'application/octet-stream',
      'X-Original-Filename': filename,
      'X-Metadata-Location': 'embedded',
      'X-Author-DID': author.did,
      'X-Submitter-DID': author.did,
    },
    body: Buffer.from(JSON.stringify(doc), 'utf8'),
  })
  const text = await r.text()
  let json = null
  try { json = JSON.parse(text) } catch {}
  return { status: r.status, json, text }
}

// ---------------------------------------------------------------- run

console.log(`node ${base}\n`)

const coach = await createPersona(newIdentity('coach'))
const parent = await createPersona(newIdentity('parent'))
const partyB = await createPersona(newIdentity('partyb'))
const verifier = await createPersona(newIdentity('verifier'))
const appearedA = await createPersona(newIdentity('appeareda'))
const appearedB = await createPersona(newIdentity('appearedb'))
const owner = await createPersona(newIdentity('owner'))

console.log('1. consent form — private, open signing')
const consent = envelope(coach, 'private', {
  requestType: 'consent-form', type: 'consent-form', title: 'Consent',
  signingPolicy: 'open', issuerDID: coach.did, issuerName: 'Coach',
  consentText: 'CONSENT FORM',
}, 'CONSENT FORM\n\nI agree.')

const cr = await publish(coach, consent, 'consent-form.json')
check('the client envelope publishes', cr.status === 200, `HTTP ${cr.status} ${cr.text.slice(0, 200)}`)

const code = cr.json?.accessCode
check('an access code is minted', !!code, `accessCode=${code}`)
if (code) {
  const rr = await fetch(`${base}/api/documents/by-access-code/${encodeURIComponent(code)}`)
  const rj = rr.ok ? await rr.json() : null
  check('the code resolves to the document', rr.ok && !!rj, `HTTP ${rr.status}`)
  check('resolution reports it open to signers',
    rj?.openToSigners === true || rj?.signingPolicy === 'open', JSON.stringify(rj).slice(0, 200))
}
if (cr.json?.documentId) {
  const ch = await fetch(`${base}/api/documents/${cr.json.documentId}/request-challenge`, {
    method: 'POST', headers: { 'content-type': 'application/json' },
    body: JSON.stringify({ documentId: cr.json.documentId, signerDID: parent.did }),
  })
  check('a stranger on no roster is accepted for signing', ch.ok,
    `HTTP ${ch.status} ${(await ch.text()).slice(0, 160)}`)

  const sg = await fetch(`${base}/api/documents/${cr.json.documentId}/signatures`)
  if (sg.ok) {
    const s = await sg.json()
    check('the author is verified, not left owing a signature',
      (s.signatures || []).some(x => x.signer === coach.did && x.status === 'verified'),
      JSON.stringify((s.signatures || []).map(x => x.signer.slice(0, 18) + ':' + x.status)))
  }
}

console.log('\n2. milestone contract — party lists must raise requiredSignatures')
const contract = envelope(coach, 'private', {
  requestType: 'milestone-contract', type: 'milestone-contract', title: 'Contract',
  participants: [partyB.did], verifiers: [verifier.did], verifierDID: verifier.did,
}, 'MILESTONE CONTRACT')

const mr = await publish(coach, contract, 'milestone-contract.json')
check('the milestone envelope publishes', mr.status === 200, `HTTP ${mr.status} ${mr.text.slice(0, 200)}`)
if (mr.json?.documentId) {
  const sg = await fetch(`${base}/api/documents/${mr.json.documentId}/signatures`)
  const s = sg.ok ? await sg.json() : null
  const rows = (s?.signatures || []).map(x => x.signer.slice(0, 18) + ':' + x.role + ':' + x.status)
  check('requiredSignatures counts author + party + verifier (3, not 1)',
    s?.requiredSignatures === 3, `requiredSignatures=${s?.requiredSignatures} rows=${rows.join(' | ')}`)
  check('the named party and the verifier are both pending signers',
    (s?.signatures || []).some(x => x.signer === partyB.did) &&
    (s?.signatures || []).some(x => x.signer === verifier.did), rows.join(' | '))
  // The response reports completeness as `status` ("pending" | "signing" | "complete"),
  // not a boolean. Asserting on a field that does not exist passes for the wrong reason.
  check('the contract is not complete on publish', s?.status !== 'complete', `status=${s?.status}`)
}

// --- the remaining four converted flows -----------------------------------------------
//
// Consent and milestone above cover the two mechanisms — open signing, and party lists that
// raise requiredSignatures. These four reuse them, but each passes a different party shape,
// and one of them (credentials) passes none at all. A self-attested package that publishes
// but never completes would look exactly like success from the client.

console.log('\n3. the other four converted flows')

async function publishFlow({ label, author, extraMeta, content, filename, expectRequired, expectPending }) {
  const doc = envelope(author, 'private', extraMeta, content)
  const r = await publish(author, doc, filename)
  if (!check(`${label} publishes`, r.status === 200, `HTTP ${r.status} ${r.text.slice(0, 200)}`)) return null

  const sg = await fetch(`${base}/api/documents/${r.json.documentId}/signatures`)
  const s = sg.ok ? await sg.json() : null
  const rows = (s?.signatures || []).map(x => x.signer.slice(0, 18) + ':' + x.role + ':' + x.status)

  check(`${label} requires ${expectRequired} signature${expectRequired === 1 ? '' : 's'}`,
    s?.requiredSignatures === expectRequired,
    `requiredSignatures=${s?.requiredSignatures} rows=${rows.join(' | ')}`)

  for (const p of expectPending ?? []) {
    check(`${label} lists ${p.label} as a signer`,
      (s?.signatures || []).some(x => x.signer === p.did), rows.join(' | '))
  }
  check(`${label} records its author verified`,
    (s?.signatures || []).some(x => x.signer === author.did && x.status === 'verified'),
    rows.join(' | '))
  return s
}

await publishFlow({
  label: 'notarial certificate', author: coach, filename: 'notarial-certificate.json',
  content: 'NOTARIAL CERTIFICATE',
  extraMeta: {
    requestType: 'notarial-certificate', type: 'notarial-certificate',
    title: 'Notarial certificate', actType: 'Signature witnessed',
    notaryDID: coach.did, notaryName: 'Coach',
    participants: [appearedA.did, appearedB.did],
  },
  expectRequired: 3,
  expectPending: [{ label: 'the first appearer', did: appearedA.did },
                  { label: 'the second appearer', did: appearedB.did }],
})

// The one with no party list at all. Self-attested and self-addressed, so it should be
// complete the moment it is published rather than waiting on a signature nobody owes.
const sealed = await publishFlow({
  label: 'credential package', author: coach, filename: 'credential-package.json',
  content: 'CREDENTIAL PACKAGE MANIFEST',
  extraMeta: {
    requestType: 'credential-package', type: 'credential-package',
    title: 'Sealed credentials', sealedBy: coach.did, packageHash: 'deadbeef',
  },
  expectRequired: 1,
})
check('credential package is complete on publish, not left hanging',
  sealed?.status === 'complete', `status=${sealed?.status}`)

await publishFlow({
  label: 'milestone verdict', author: verifier, filename: 'milestone-verdict.json',
  content: 'MILESTONE VERDICT',
  extraMeta: {
    requestType: 'milestone-verdict', type: 'milestone-verdict', title: 'Verdict',
    verdict: 'complete', milestoneId: 'm1', verifierDID: verifier.did,
    participants: [coach.did, partyB.did],
  },
  expectRequired: 3,
  expectPending: [{ label: 'party A', did: coach.did }, { label: 'party B', did: partyB.did }],
})

await publishFlow({
  label: 'publishing access request', author: parent, filename: 'publishing-access-request.json',
  content: '{"type":"publishing-access-request"}',
  extraMeta: {
    requestType: 'publishing-access', type: 'publishing-access-request',
    title: 'Publishing access request', requesterDID: parent.did, requestedLabel: 'chem',
    participants: [owner.did],
  },
  expectRequired: 2,
  expectPending: [{ label: 'the domain owner', did: owner.did }],
})

console.log(fails === 0 ? '\nall checks passed' : `\n${fails} FAILED`)
process.exit(fails === 0 ? 0 : 1)
