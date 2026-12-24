import CryptoKit
import XCTest
@testable import Core451

/// A persona with software keys, as the simulator has.
struct TestPersona451 {
    let did: String
    let signing: MLDSA65.PrivateKey
    let sealing: MLKEM768.PrivateKey

    init(_ name: String = UUID().uuidString.lowercased()) throws {
        did = "did:451:" + name
        signing = try MLDSA65.PrivateKey()
        sealing = try MLKEM768.PrivateKey()
    }

    func client(_ base: URL) -> Publish451Client {
        let s = signing, k = sealing
        return Publish451Client(baseURL: base, did: did, signingKey: { s }, sealingKey: { k })
    }
}

/// The bytes the server rebuilds and verifies. Written out literally: comparing the client's
/// builder with itself would prove nothing.
final class Publish451WireTests: XCTestCase {
    func testSignMessageBytes() {
        let m = Publish451.signMessage(manifestHash: "ab", documentHash: "sha256:cd", signer: "did:451:bbbbbbbb",
                                       role: "witness", answersHash: nil)
        XCTAssertEqual(String(data: m, encoding: .utf8),
                       "451-SIGN-V1\nrequest: ab\ndocument: sha256:cd\nsigner: did:451:bbbbbbbb\nrole: witness\nanswers: none")
    }

    func testDeclineMessageBytes() {
        let m = Publish451.declineMessage(manifestHash: "ab", signer: "did:451:bbbbbbbb", role: "participant")
        XCTAssertEqual(String(data: m, encoding: .utf8),
                       "451-DECLINE-V1\nrequest: ab\nsigner: did:451:bbbbbbbb\nrole: participant")
    }

    func testAuthMessageHashesTheBody() {
        let m = Publish451.authMessage(method: "POST", pathAndQuery: "/api/auth/session", timestamp: "2026-12-23T18:00:00Z", body: Data())
        XCTAssertEqual(String(data: m, encoding: .utf8),
                       "451-AUTH-V1\nPOST\n/api/auth/session\n2026-12-23T18:00:00Z\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }

    func testManifestCanonicalFormAndRequestMessage() throws {
        let m = Publish451.Manifest(id: "did:451:request01", author: "did:451:author01", documentHash: "sha256:00",
                                    contentType: "application/pdf", size: 3,
                                    signers: [.init(did: "did:451:signer01", role: "participant")],
                                    createdAt: "2026-12-23T18:00:00Z", expiresAt: "2027-03-23T18:00:00Z")
        let expected = #"{"author":"did:451:author01","contentType":"application/pdf","createdAt":"2026-12-23T18:00:00Z","documentHash":"sha256:00","expiresAt":"2027-03-23T18:00:00Z","id":"did:451:request01","signers":[{"did":"did:451:signer01","role":"participant"}],"size":3,"v":1}"#
        XCTAssertEqual(String(data: try m.canonical(), encoding: .utf8), expected)
        XCTAssertEqual(String(data: try m.requestMessage(), encoding: .utf8), "451-REQUEST-V1\n" + expected)
    }

    func testAnswersHashIsOverCanonicalAnswers() throws {
        let a = try Publish451.answersHash(["b": "2", "a": "1/x"])
        XCTAssertEqual(a, "sha256:" + Publish451.sha256Hex(Data(#"{"a":"1/x","b":"2"}"#.utf8)))
    }

    func testAPersonaRecordWithASwappedSealingKeyIsRefused() throws {
        let p = try TestPersona451()
        var record = Publish451.PersonaRecord(did: p.did, displayName: "Bee", signingKey: p.signing.publicKey,
                                              sealingKey: p.sealing.publicKey)
        let sig = try p.signing.signature(for: record.signedMessage()).base64EncodedString()
        let good = Publish451.PersonaView(record: record, signature: sig, algorithm: "ML-DSA-65", emailVerified: false)
        XCTAssertNoThrow(try good.verified())

        // A server, or anyone in the middle, substituting their own sealing key.
        record.sealingKey = try MLKEM768.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        let swapped = Publish451.PersonaView(record: record, signature: sig, algorithm: "ML-DSA-65", emailVerified: false)
        XCTAssertThrowsError(try swapped.verified())
    }
}

final class RequestSealerTests: XCTestCase {
    func record(for sealed: Publish451.SealedRequest, signer: String) -> Publish451.RequestRecord {
        let m = Publish451.Manifest(id: "did:451:request01", author: "did:451:author01", documentHash: sealed.documentHash,
                                    contentType: "text/plain", size: sealed.size, signers: [.init(did: signer, role: "participant")],
                                    createdAt: "2026-12-23T18:00:00Z", expiresAt: "2027-03-23T18:00:00Z")
        return Publish451.RequestRecord(manifest: m, authorSignature: "", algorithm: "ML-DSA-65", manifestHash: (try? m.hash()) ?? "",
                                        signatures: [], declines: [], completedAt: nil, ledger: nil)
    }

    func testEachRecipientOpensItAndTheHashIsChecked() throws {
        let a = try TestPersona451(), b = try TestPersona451()
        let doc = Data("I agree to the terms.".utf8)
        let meta = Publish451.SealedMeta(title: "Release", note: "please sign", consentText: "I consent")
        let sealed = try Publish451.RequestSealer.seal(doc, meta: meta, to: [a.did: a.sealing.publicKey, b.did: b.sealing.publicKey])
        XCTAssertEqual(sealed.content.count, doc.count + Publish451.sealOverhead, "the server checks exactly this")
        XCTAssertEqual(Set(sealed.keys.keys), [a.did, b.did])

        for p in [a, b] {
            let opened = try Publish451.RequestSealer.open(record(for: sealed, signer: b.did), content: sealed.content,
                                                           meta: sealed.meta, key: sealed.keys[p.did]!, as: p.did, using: p.sealing)
            XCTAssertEqual(opened.document, doc)
            XCTAssertEqual(opened.meta, meta)
        }
    }

    func testOneRecipientsKeyDoesNotOpenForAnother() throws {
        let a = try TestPersona451(), b = try TestPersona451()
        let sealed = try Publish451.RequestSealer.seal(Data("x".utf8), meta: .init(title: "t"), to: [a.did: a.sealing.publicKey])
        // b presents a's sealed key: the DID is the HKDF salt, so it can't be carried across.
        XCTAssertThrowsError(try Publish451.RequestSealer.open(record(for: sealed, signer: b.did), content: sealed.content,
                                                               meta: sealed.meta, key: sealed.keys[a.did]!, as: b.did, using: b.sealing))
    }

    func testADocumentThatIsntTheOneNamedIsRefused() throws {
        let b = try TestPersona451()
        let sealed = try Publish451.RequestSealer.seal(Data("the real terms".utf8), meta: .init(title: "t"), to: [b.did: b.sealing.publicKey])
        var r = record(for: sealed, signer: b.did)
        r.manifest.documentHash = Publish451.RequestSealer.documentHash(Data("other terms".utf8))
        XCTAssertThrowsError(try Publish451.RequestSealer.open(r, content: sealed.content, meta: sealed.meta,
                                                               key: sealed.keys[b.did]!, as: b.did, using: b.sealing)) { e in
            guard case Publish451.Failure.documentMismatch = e else { return XCTFail("\(e)") }
        }
    }
}

/// The whole flow against a running Publish451, which is the only real check that the client and
/// server agree byte for byte. Set `PUBLISH451_E2E_URL` (e.g. http://127.0.0.1:8890) with the
/// server on its dev store (`Publish451/Scripts/dev-store.sh`).
final class Publish451LiveTests: XCTestCase {
    var base: URL!

    override func setUpWithError() throws {
        guard let s = ProcessInfo.processInfo.environment["PUBLISH451_E2E_URL"], let u = URL(string: s) else {
            throw XCTSkip("set PUBLISH451_E2E_URL to a running Publish451")
        }
        base = u
    }

    func personas() async throws -> (TestPersona451, TestPersona451, TestPersona451) {
        let a = try TestPersona451(), b = try TestPersona451(), c = try TestPersona451()
        for (p, name) in [(a, "Author"), (b, "Bee"), (c, "Cee")] {
            try await p.client(base).register(displayName: name)
        }
        return (a, b, c)
    }

    func testSubmitFindOpenSignComplete() async throws {
        let (a, b, c) = try await personas()
        let author = a.client(base), bee = b.client(base), cee = c.client(base)
        let doc = Data("%PDF-1.4 pretend\n".utf8)
        let meta = Publish451.SealedMeta(title: "Field trip release", note: "Sign by Friday", consentText: "I agree")

        let submitted = try await author.submit(document: doc, contentType: "application/pdf", meta: meta,
                                                signers: [.init(did: b.did, role: "participant"), .init(did: c.did, role: "witness")])
        let id = submitted.manifest.id
        XCTAssertEqual(submitted.manifest.author, a.did)

        let inbox = try await bee.inbox(.toSign)
        XCTAssertTrue(inbox.contains { $0.id == id }, "the request is in the signer's inbox")

        let opened = try await bee.open(id)
        XCTAssertEqual(opened.document, doc)
        XCTAssertEqual(opened.meta, meta)
        let afterB = try await bee.sign(opened, answers: ["agree": "yes"])
        XCTAssertTrue(afterB.hasSigned(b.did))
        XCTAssertEqual(afterB.signatures.first { $0.did == b.did }?.answersHash, try Publish451.answersHash(["agree": "yes"]))
        XCTAssertNil(afterB.completedAt)
        let beeToSign = try await bee.inbox(.toSign)
        XCTAssertFalse(beeToSign.contains { $0.id == id }, "signed requests leave to-sign")

        let done = try await cee.sign(try await cee.open(id))
        XCTAssertNotNil(done.completedAt)
        XCTAssertNotNil(done.ledger, "the completion is on the ledger")

        // The author can open their own request too: they're sealed to.
        let mine = try await author.open(id)
        XCTAssertEqual(mine.document, doc)
        let sent = try await author.inbox(.sent)
        XCTAssertNotNil(sent.first { $0.id == id }?.completedAt)

        // Signing twice is refused by the create-only write.
        do { _ = try await bee.sign(opened); XCTFail("signed twice") } catch let Publish451.Failure.server(status, _) {
            XCTAssertEqual(status, 409)
        }
    }

    func testDeclineEndsIt() async throws {
        let (a, b, c) = try await personas()
        let author = a.client(base), bee = b.client(base), cee = c.client(base)
        let r = try await author.submit(document: Data("terms".utf8), contentType: "text/plain", meta: .init(title: "t"),
                                        signers: [.init(did: b.did, role: "participant"), .init(did: c.did, role: "participant")])
        let declined = try await bee.decline(try await bee.open(r.manifest.id).record)
        XCTAssertTrue(declined.isDeclined)

        let ceeInbox = try await cee.inbox(.toSign)
        XCTAssertFalse(ceeInbox.contains { $0.id == r.manifest.id }, "a declined request leaves everyone's inbox")
        do { _ = try await cee.sign(try await cee.open(r.manifest.id)); XCTFail("signed after a decline") }
        catch let Publish451.Failure.server(status, _) { XCTAssertEqual(status, 409) }
        let sent = try await author.inbox(.sent)
        XCTAssertNotNil(sent.first { $0.id == r.manifest.id }?.declinedAt)
    }

    func testAnOutsiderCantSeeIt() async throws {
        let (a, b, _) = try await personas()
        let r = try await a.client(base).submit(document: Data("x".utf8), contentType: "text/plain", meta: .init(title: "t"),
                                                signers: [.init(did: b.did, role: "participant")])
        let stranger = try TestPersona451()
        try await stranger.client(base).register(displayName: "Stranger")
        do { _ = try await stranger.client(base).request(r.manifest.id); XCTFail("an outsider read it") }
        catch let Publish451.Failure.server(status, _) { XCTAssertEqual(status, 404) }
    }
}
