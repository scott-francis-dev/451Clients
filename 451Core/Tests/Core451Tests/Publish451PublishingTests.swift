import CryptoKit
import XCTest
@testable import Core451

/// Publishing's signed bytes, written out literally as the server rebuilds them.
final class Publish451PublishingWireTests: XCTestCase {
    func testAPublishManifestSignsAsAPublish() throws {
        let m = Publish451.Manifest.publish(id: "did:451:doc00001", author: "did:451:author01", documentHash: "sha256:00",
                                            contentType: "text/plain", size: 3, audience: .world, signers: [],
                                            metadata: ["title": "Minutes 1/2"], concepts: ["Q42"],
                                            createdAt: "2026-12-23T18:00:00Z", expiresAt: "2027-03-23T18:00:00Z")
        let expected = #"{"accessrights":"public","audience":"world","author":"did:451:author01","concepts":["Q42"],"contentType":"text/plain","createdAt":"2026-12-23T18:00:00Z","custody":"451","documentHash":"sha256:00","expiresAt":"2027-03-23T18:00:00Z","id":"did:451:doc00001","kind":"publish","metadata":{"title":"Minutes 1/2"},"signers":[],"size":3,"v":1}"#
        XCTAssertEqual(String(data: try m.canonical(), encoding: .utf8), expected)
        XCTAssertEqual(String(data: try m.requestMessage(), encoding: .utf8), "451-PUBLISH-V1\n" + expected)
        XCTAssertTrue(m.isWorld)

        let named = Publish451.Manifest.publish(id: "did:451:doc00002", author: "did:451:author01", documentHash: "sha256:00",
                                                contentType: "text/plain", size: 3, audience: .named, signers: [],
                                                readers: ["did:451:reader01"], createdAt: "2026-12-23T18:00:00Z",
                                                expiresAt: "2027-03-23T18:00:00Z")
        XCTAssertEqual(String(data: try named.canonical(), encoding: .utf8),
                       #"{"accessrights":"private","audience":"named","author":"did:451:author01","contentType":"text/plain","createdAt":"2026-12-23T18:00:00Z","custody":"451","documentHash":"sha256:00","expiresAt":"2027-03-23T18:00:00Z","id":"did:451:doc00002","kind":"publish","readers":["did:451:reader01"],"signers":[],"size":3,"v":1}"#)
        XCTAssertEqual(named.roster, ["did:451:author01", "did:451:reader01"])
    }

    func testARequestDecodedFromTheServerHashesAsItWasSigned() throws {
        // The fields a publish adds are absent from a request, so its bytes are unchanged.
        let json = #"{"author":"did:451:author01","contentType":"application/pdf","createdAt":"2026-12-23T18:00:00Z","documentHash":"sha256:00","expiresAt":"2027-03-23T18:00:00Z","id":"did:451:request01","signers":[{"did":"did:451:signer01","role":"participant"}],"size":3,"v":1}"#
        let m = try JSONDecoder().decode(Publish451.Manifest.self, from: Data(json.utf8))
        XCTAssertEqual(String(data: try m.canonical(), encoding: .utf8), json)
        XCTAssertFalse(m.isPublish)
    }

    func testRevokeMessageBytes() {
        XCTAssertEqual(String(data: Publish451.revokeMessage(id: "did:451:doc00001", manifestHash: "ab", reason: "x"), encoding: .utf8),
                       "451-REVOKE-V1\ndocument: did:451:doc00001\nrequest: ab\nreason: sha256:2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881")
        XCTAssertEqual(String(data: Publish451.revokeMessage(id: "did:451:doc00001", manifestHash: "ab", reason: nil), encoding: .utf8),
                       "451-REVOKE-V1\ndocument: did:451:doc00001\nrequest: ab\nreason: none")
    }

    func testAttestationStatementBytes() throws {
        let s = Publish451.AttestationStatement(
            v: 1, id: "did:451:attest01", author: "did:451:author01", custody: "committed", custodian: nil,
            heldAt: "https://files.example/a/b.mov", audience: "world", title: nil, captureSessionId: nil, capturedAt: nil,
            place: "51.5074,-0.1278", media: [.init(sequence: 0, kind: "video", hash: "sha256:00", size: 9)],
            createdAt: "2026-12-25T18:00:00Z")
        let expected = #"{"audience":"world","author":"did:451:author01","createdAt":"2026-12-25T18:00:00Z","custody":"committed","heldAt":"https://files.example/a/b.mov","id":"did:451:attest01","media":[{"hash":"sha256:00","kind":"video","sequence":0,"size":9}],"place":"51.5074,-0.1278","v":1}"#
        XCTAssertEqual(String(data: try s.canonical(), encoding: .utf8), expected)
        XCTAssertEqual(String(data: try s.message(), encoding: .utf8), "451-ATTEST-V3\n" + expected)
    }

    func testPlacesAreCoarse() {
        XCTAssertEqual(Publish451.AttestationStatement.place(latitude: 51.507351, longitude: -0.127758), "51.5074,-0.1278")
        XCTAssertEqual(Publish451.AttestationStatement.place(latitude: 10, longitude: -0.00001), "10,0")
        XCTAssertEqual(Publish451.AttestationStatement.place(latitude: -33.86, longitude: 151.2), "-33.86,151.2")
    }

    func testAccessCodesAreReadAsTheServerReadsThem() {
        for s in ["451-7K3M-Q9TD", "451-7k3m-q9td", "4517K3MQ9TD", "7K3MQ9TD", "451 7K3M Q9TD"] {
            XCTAssertEqual(Publish451.AccessCode.canonical(s), "451-7K3M-Q9TD", s)
        }
        XCTAssertEqual(Publish451.AccessCode.canonical("451-OIL0-0000"), "451-0110-0000")
        for s in ["451-7892", "451-7K3M-Q9TU", "452-7K3M-Q9TD", ""] { XCTAssertNil(Publish451.AccessCode.canonical(s), s) }
    }
}

/// Publishing against a running Publish451 (`PUBLISH451_E2E_URL`), so the server, not the client,
/// judges the bytes.
final class Publish451PublishingLiveTests: XCTestCase {
    var base: URL!

    override func setUpWithError() throws {
        guard let s = ProcessInfo.processInfo.environment["PUBLISH451_E2E_URL"], let u = URL(string: s) else {
            throw XCTSkip("set PUBLISH451_E2E_URL to a running Publish451")
        }
        base = u
    }

    func registered(_ name: String) async throws -> TestPersona451 {
        let p = try TestPersona451()
        try await p.client(base).register(displayName: name)
        return p
    }

    func testAWorldPublishIsPublicFoundByItsCodeAndRevoked() async throws {
        let a = try await registered("Author")
        let author = a.client(base)
        let doc = Data("Minutes of the client test, \(UUID()).\n".utf8)
        let r = try await author.publish(document: doc, contentType: "text/plain", audience: .world,
                                         metadata: ["title": "Client minutes", "description": "From the client"])
        XCTAssertNotNil(r.completedAt, "a solo publish completes at once")
        XCTAssertNotNil(r.ledger)
        let id = r.manifest.id

        let opened = try await author.open(id)
        XCTAssertEqual(opened.document, doc)
        XCTAssertEqual(opened.meta.title, "Client minutes")

        // Its code, given by the author, found by someone with no persona at all.
        let code = try await author.accessCode(for: r)
        XCTAssertEqual(Publish451.AccessCode.canonical(code), code)
        let again = try await author.accessCode(for: r)
        XCTAssertEqual(again, code)
        let anyone = try TestPersona451().client(base)
        let found = try await anyone.resolve(code: code.lowercased())
        XCTAssertEqual(found?.id, id)
        XCTAssertEqual(found?.kind, "publish")
        let view = try await author.document(id)
        XCTAssertEqual(view.accessCode, code)
        if let url = view.publicURL {
            XCTAssertEqual(found?.publicURL, url)
            let (served, _) = try await URLSession.shared.data(from: URL(string: url)!)
            XCTAssertEqual(served, doc, "served publicly, byte for byte")
        }
        let nothing = try await anyone.resolve(code: "451-0000-0000")
        XCTAssertNil(nothing)

        let revoked = try await author.revoke(r, reason: "Published from a test")
        XCTAssertTrue(revoked.isRevoked)
        XCTAssertNotNil(revoked.revocationLedger)
        let after = try await anyone.resolve(code: code)
        XCTAssertEqual(after?.revoked, true)
        XCTAssertNil(after?.publicURL)
    }

    func testANamedPublishIsSealedToItsRosterAndSignedLikeARequest() async throws {
        let a = try await registered("Author"), b = try await registered("Bee"), c = try await registered("Reader")
        let author = a.client(base), bee = b.client(base), reader = c.client(base)
        let doc = Data("Board resolution, \(UUID()).\n".utf8)
        let meta = Publish451.SealedMeta(title: "Resolution", note: "for the board")
        let r = try await author.publish(document: doc, contentType: "text/plain", audience: .named,
                                         signers: [.init(did: b.did, role: "participant")], readers: [c.did], meta: meta)
        XCTAssertNil(r.completedAt)
        let toSign = try await bee.inbox(.toSign)
        XCTAssertEqual(toSign.first { $0.id == r.manifest.id }?.kind, "publish")

        let opened = try await bee.open(r.manifest.id)
        XCTAssertEqual(opened.document, doc)
        XCTAssertEqual(opened.meta, meta)
        let done = try await bee.sign(opened)
        XCTAssertNotNil(done.ledger, "complete, and on the ledger")
        let read = try await reader.open(r.manifest.id)
        XCTAssertEqual(read.document, doc, "a named reader opens it without signing")

        // Only the author gives the code, or revokes.
        do { _ = try await bee.accessCode(for: done); XCTFail("a signer gave the code") }
        catch let Publish451.Failure.server(status, _) { XCTAssertEqual(status, 403) }
        do { _ = try await bee.revoke(done); XCTFail("a signer revoked it") }
        catch let Publish451.Failure.server(status, _) { XCTAssertEqual(status, 403) }
    }

    func testAnAttestationIsSignedRecordedAndChecked() async throws {
        let a = try await registered("Witness")
        let me = a.client(base)
        let clip = Data("pretend video \(UUID())".utf8)
        let v = try await me.attest(media: [.init(hashing: clip, kind: "video", mediaType: "video/quicktime")],
                                    heldAt: URL(string: "https://files.example/clip.mov"), audience: .world,
                                    title: "North door", captureSessionId: "cap-1", capturedAt: Date().addingTimeInterval(-60),
                                    place: Publish451.AttestationStatement.place(latitude: 51.507351, longitude: -0.127758))
        XCTAssertEqual(v.record.attestation.statement.media.first?.hash, Publish451.RequestSealer.documentHash(clip))
        let anyone = try await registered("Reader")
        let read = try await anyone.client(base).attestation(v.record.attestation.statement.id)
        XCTAssertEqual(read, v, "read back by someone else, its signature checked against the author's key")

        let hidden = try await me.attest(media: [.init(hashing: clip)], audience: .private)
        do { _ = try await anyone.client(base).attestation(hidden.record.attestation.statement.id); XCTFail("read a private attestation") }
        catch let Publish451.Failure.server(status, _) { XCTAssertEqual(status, 404) }
        let mine = try await me.attestation(hidden.record.attestation.statement.id)
        XCTAssertEqual(mine, hidden)
    }
}
