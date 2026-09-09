# Submitter signatures for PDFs — the fixed-width hole

Status: **client side implemented, server side not built.** Nothing publishes this way yet.
Reference implementation: `Common/Services/Server451PDFEnvelope.swift`.
Tests: `wordsmatterTests/PDFEnvelopeTests.swift`.

## The problem

For a non-JSON document the submitter digest is SHA-256 of the whole file. The signature lives
*inside* that file, in the XMP packet. You cannot sign bytes that contain the signature.

The JSON path solves this by blanking `submitterSignature` and re-serialising — the field's
width is free to change because nothing downstream depends on byte offsets.

A PDF cannot do that. Its cross-reference table stores absolute byte offsets and lives outside
the XMP packet, so growing the signature by one character shifts every later object and
invalidates offsets the hash covers. A PDF that re-serialised after signing would break its own
signature.

## The scheme

`submitterSignature` occupies a **fixed-width hole**. It is always exactly 128 characters in the
embedded bytes, before and after signing.

```
before signing   "submitterSignature":"................................................"   (128 × '.')
after signing    "submitterSignature":"MEUCIQDf…==......................................"   (base64, then '.' to 128)
```

```
digest = SHA-256( entire file, with those 128 characters restored to '.' )
message = "451-SUBMIT:<authorDID>:<accessrights>:<digest>"
```

Same as the JSON path, so `accessrights` still cannot be changed after the fact.

### Why '.' as the pad

Not in the base64 alphabet, so stripping the pad is unambiguous. Not whitespace, because the
XMP parser trims element text and would eat it.

### Signature encoding

Base64 of the DER representation — the same encoding the JSON path uses, so the verify path
does not fork on document format. DER P-256 is at most 72 bytes, so at most 96 base64
characters; 128 leaves headroom.

## What the server must do

To verify a PDF:

1. Locate the byte sequence `"submitterSignature":"` in the file.
   **Require exactly one occurrence.** More than one, reject — "first one wins" lets an
   attacker append a second field and choose which is verified.
2. The 128 bytes following it are the signature field. A `"` must sit immediately after them;
   if not, the width contract was not honoured — reject.
3. Copy the file, overwrite those 128 bytes with 128 `.`, and SHA-256 the result. That is the
   digest.
4. The signature is the field with trailing `.` stripped, base64-decoded as DER.
5. Verify over `451-SUBMIT:<authorDID>:<accessrights>:<digest>`.

`Server451PDFEnvelope.canonicalDigest(ofSignedPDF:)` is steps 1–3 and is the function to
mirror.

## Properties worth keeping

- **Everything else is signed.** Page content, the PDF Info dictionary, and every other field
  in the XMP packet are all inside the digest. Excising the whole XMP packet instead — the
  first thing suggested — would have left the authoring tool's title and author unsigned and
  freely editable after signing, which sits badly beside `11222ad` ("Stop publishing the title
  of a sealed document").
- **Appended revisions break it.** Because the digest covers the entire file rather than a byte
  range with a hole cut around the signature, an incremental update appended after the signed
  region changes the digest. That is the classic attack on PDF ByteRange signatures, and this
  scheme is not vulnerable to it. Covered by `tamperingWithPageContentBreaksTheDigest`.
- **The file length never changes when the signature is written.** Enforced in
  `writeSignature`, asserted by `signingDoesNotChangeFileLength`.

## Two encoding constraints, both found by testing rather than by reading

The XMP packet rides in the PDF's Info dictionary, and PDFKit writes that value as a PDF
**literal string**. Two consequences, and the second was a surprise:

**The embedded bytes must be pure ASCII.** A PDF string containing non-ASCII is written as
UTF-16BE, every character becomes two bytes, and the `"submitterSignature":"` marker stops
existing as a byte sequence.

**The embedded JSON must contain no backslash.** PDF literal-string encoding escapes `\`, so
one backslash in the JSON lands in the file as two. Since the server reads the packet out of
the raw bytes, it parses the doubled form: `—` written as `—` comes back as a literal
backslash-u-2-0-1-4, and an escaped quote (`\"`) terminates the JSON string early. Observed
directly — a title of `em—dash and "quote"` embedded as:

```
"title":"em\\u2014dash and \\"quote\\""
```

Quotes themselves are safe: PDF literals escape only `\`, `(` and `)`.

These pull against each other — the obvious fix for the first is `\uXXXX`, which violates the
second. The spelling that satisfies both is an **XML numeric character reference**: `&#8212;`
is ASCII, needs no backslash, and `XMLParser` resolves it back to the original character
before the JSON is ever parsed. The server sees the real string and never learns this happened.

What remains unrepresentable is a value carrying a quote, a backslash, or a control character —
JSON has no backslash-free spelling for those. Those are **refused at build time**
(`EnvelopeError.unencodableMetadata`) rather than published wrong, since a silently mangled
title is worse than a failed publish. A real XMP metadata stream would lift the restriction;
see below.

Covered by `embeddedBytesContainNoBackslashAndNoNonASCII`,
`theServerCanReadBackWhatWeEmbedded` (which walks the server's own path — byte-scan, then
`XMLParser`, then JSON), and `aValueNeedingAJSONEscapeIsRefusedRatherThanCorrupted`.

## Open question for the server side

This changes what is hashed for binaries. The on-chain document hash covers the *embedded*
bytes, so adopting this moves every hash for the PDF format. That was deferred as cheap while
the production chain was short — last recorded at height 1, but `/api/blockchain/status` 404s
on both `:8880` and `:8883`, so it wants re-confirming before anyone commits to a migration
story. The cost only grows.

## The durable fix, not built

Carrying the packet in the Info dictionary is what imposes both encoding constraints. XMP is
meant to live in a **metadata stream** — a PDF object with `/Type /Metadata /Subtype /XML`
holding raw, unescaped, uncompressed bytes. In a stream there is no literal-string escaping, so
backslashes and UTF-8 both survive untouched and the refusal above disappears.

PDFKit does not expose stream creation, so this means writing the object and patching the xref
by hand. Worth doing if metadata values with quotes turn out to be common; not worth doing
speculatively. The digest scheme itself is unaffected either way — the hole and the whole-file
hash work the same in a stream.

## Not covered

`.txt` / `.md` and images. Text has no branch in the extractor at all — `determineFileType`
sniffs bytes only and returns `.unknown` — and `extractImageMetadata` returns raw ImageIO
properties without looking for a 451 block. Neither is caused by anything client-side, and
neither is addressed here.
