// AttestationTests.swift
//
// The attestation path: 451 records that a document existed without holding it.
//
// The thing worth testing hard is `canonicalInput`. It is the string the author signs and the
// server independently rebuilds, so any disagreement about it — a separator, an absent
// optional, the order of media — produces a signature that simply does not verify. That failure
// arrives as "author signature does not verify", which reads like a key problem and is not one.
//
// The expected strings below are written out in full rather than built by calling the same
// function, so a change to the format has to be made twice on purpose.

import Testing
import Foundation
import CryptoKit
@testable import thesis

@MainActor
struct AttestationTests {

    private static let did = "did:451:aa11bb22-cc33-dd44-ee55-ff6677889900"

    @Test func canonicalInputForAnOrdinaryDocument() {
        let media = [Server451Attestation.MediaItem(hash: "abc123", kind: "document", sequence: 0)]
        let input = Server451Attestation.canonicalInput(
            authorDID: Self.did,
            custody: .committed,
            audience: .publicAudience,
            title: "Deed of Gift",
            captureSessionId: nil,
            media: media
        )
        #expect(input == "451-ATTEST-V2:\(Self.did):committed:public:Deed of Gift:NONE:0:document:abc123")
    }

    @Test func absentOptionalsAreTheLiteralWordNONE() {
        // Not empty strings. An empty title would produce "::" and a signature the server
        // cannot reproduce — the kind of mismatch that looks like a broken key.
        let input = Server451Attestation.canonicalInput(
            authorDID: Self.did,
            custody: .custodian,
            audience: .named,
            title: nil,
            captureSessionId: nil,
            media: [Server451Attestation.MediaItem(hash: "ff", kind: "document", sequence: 0)]
        )
        #expect(input == "451-ATTEST-V2:\(Self.did):custodian:named:NONE:NONE:0:document:ff")
    }

    @Test func mediaIsOrderedBySequenceNotByArrayOrder() {
        // The keystone pair is two photographs whose order is part of the claim. If the client
        // sorts differently from the server, the signature covers a different string.
        let shuffled = [
            Server451Attestation.MediaItem(hash: "second", kind: "photo", sequence: 1),
            Server451Attestation.MediaItem(hash: "first", kind: "photo", sequence: 0),
        ]
        let input = Server451Attestation.canonicalInput(
            authorDID: Self.did,
            custody: .committed,
            audience: .publicAudience,
            title: nil,
            captureSessionId: "session-7",
            media: shuffled
        )
        #expect(input.hasSuffix(":session-7:0:photo:first,1:photo:second"))
    }

    @Test func aRecordWithNoMediaStillCanonicalises() {
        // A claim about a place and time with nothing attached is allowed; the item list is
        // simply empty, which must not become the string "NONE" or a stray separator.
        let input = Server451Attestation.canonicalInput(
            authorDID: Self.did,
            custody: .committed,
            audience: .publicAudience,
            title: nil,
            captureSessionId: "session-7",
            media: []
        )
        #expect(input == "451-ATTEST-V2:\(Self.did):committed:public:NONE:session-7:")
    }

    @Test func theHashIsLowercaseHexOfSHA256() {
        // The attestation is worth exactly what the file hashes to, so this has to match what
        // anyone else computing sha256 of the same bytes would get.
        let bytes = Data("The quick brown fox jumps over the lazy dog".utf8)
        let item = Server451Attestation.MediaItem(hashing: bytes)
        #expect(item.hash == "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592")
        #expect(item.hash.count == 64)
        #expect(item.sizeBytes == bytes.count)
        #expect(item.kind == "document")
    }

    @Test func custodyCannotBe451OnThisPath() {
        // The two routes are deliberately disjoint: submit refuses anything that is not 451
        // custody, attest refuses 451. Modelling the enum without that case means an
        // unattestable attestation cannot be built here in the first place.
        #expect(Server451Attestation.Custody(rawValue: "451") == nil)
        #expect(Server451Attestation.Custody(rawValue: "committed") == .committed)
        #expect(Server451Attestation.Custody(rawValue: "custodian") == .custodian)
    }

    @Test func theReceiptDecodesTheServersResponse() throws {
        // Shape taken from the route's own response struct.
        let json = """
        {"success":true,"documentId":"did:451:7be47865-79a2-4b3a-8372-cafa89c7c527",
        "media":["abc123"],"custody":"committed","audience":"public",
        "blockchainBlockIndex":42,"blockchainBlockHash":"0000abc",
        "note":"This server holds no copy of these bytes."}
        """
        let receipt = try JSONDecoder().decode(Server451Attestation.Receipt.self,
                                               from: Data(json.utf8))
        #expect(receipt.success)
        #expect(receipt.media == ["abc123"])
        #expect(receipt.blockchainBlockIndex == 42)
    }

    @Test func aTitleContainingTheSeparatorIsNotEscaped() throws {
        // Documents a real ambiguity rather than asserting it is fine. The canonical string is
        // colon-separated with no escaping, so a title containing a colon shifts the field
        // boundaries. Both sides build the string the same way from the same parts, so the
        // signature still verifies — but anything that ever *parses* this string rather than
        // rebuilding it would be wrong, and a title is attacker-supplied text.
        let input = Server451Attestation.canonicalInput(
            authorDID: Self.did,
            custody: .committed,
            audience: .publicAudience,
            title: "Re: the matter of 0:document:deadbeef",
            captureSessionId: nil,
            media: [Server451Attestation.MediaItem(hash: "real", kind: "document", sequence: 0)]
        )
        // Seven fields by contract; more by naive splitting. Worth knowing before someone
        // writes a parser for it.
        #expect(input.split(separator: ":").count > 7)
    }
}
