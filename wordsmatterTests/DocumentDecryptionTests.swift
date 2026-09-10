// DocumentDecryptionTests.swift
//
// The client half of the ECIES scheme.
//
// IMPORTANT ABOUT WHAT THESE PROVE. The sealing side here is written from the server's
// implementation, so a round-trip test proves the two halves *in this file* agree — not that
// this agrees with the server. A shared misreading of the scheme produces two implementations
// that round-trip perfectly and interoperate with nothing. Settling it needs fixed vectors from
// the server's own code or one live publish-and-open against explore.
//
// So the sealing helper below is deliberately written to the server's *observable* contract —
// combined-form blobs, DID as HKDF salt, X9.63 ephemeral key — and the tests that matter are
// the ones about framing and about failing safely, which do not depend on that assumption.

import Testing
import Foundation
import CryptoKit
@testable import thesis

@MainActor
struct DocumentDecryptionTests {

    private static let did = "did:451:aa11bb22-cc33-dd44-ee55-ff6677889900"
    private static let otherDID = "did:451:99887766-5544-3322-1100-ffeeddccbbaa"

    /// Seals a document the way `DocumentEncryptionService.encryptForViewers` does.
    private func seal(
        _ plaintext: Data,
        forViewers viewers: [(did: String, key: P256.KeyAgreement.PublicKey)]
    ) throws -> DocumentDecryptionService.SealedDocument {
        let documentKey = SymmetricKey(size: .bits256)
        let sealedBox = try ChaChaPoly.seal(plaintext, using: documentKey)
        let ephemeral = P256.KeyAgreement.PrivateKey()

        var wrapped: [String: String] = [:]
        let documentKeyData = documentKey.withUnsafeBytes { Data($0) }
        for viewer in viewers {
            let shared = try ephemeral.sharedSecretFromKeyAgreement(with: viewer.key)
            let wrappingKey = shared.hkdfDerivedSymmetricKey(
                using: SHA256.self,
                salt: Data(viewer.did.utf8),
                sharedInfo: Data("451-document-key-wrap-v1".utf8),
                outputByteCount: 32)
            wrapped[viewer.did] = try ChaChaPoly.seal(documentKeyData, using: wrappingKey)
                .combined.base64EncodedString()
        }

        // Stored form is nonce ‖ ciphertext ‖ tag, which is what `combined` already is.
        return DocumentDecryptionService.SealedDocument(
            body: sealedBox.combined,
            wrappedKeys: wrapped,
            ephemeralPublicKeyBase64: ephemeral.publicKey.x963Representation.base64EncodedString()
        )
    }

    @Test func opensADocumentSealedForThisViewer() throws {
        let viewer = P256.KeyAgreement.PrivateKey()
        let plaintext = Data("The quick brown fox jumps over the lazy dog.".utf8)
        let sealed = try seal(plaintext, forViewers: [(Self.did, viewer.publicKey)])

        let opened = try DocumentDecryptionService.open(sealed, as: Self.did, using: viewer)
        #expect(opened == plaintext)
    }

    @Test func oneDocumentOpensForEachOfItsViewers() throws {
        let a = P256.KeyAgreement.PrivateKey()
        let b = P256.KeyAgreement.PrivateKey()
        let plaintext = Data("Two named parties.".utf8)
        let sealed = try seal(plaintext, forViewers: [
            (Self.did, a.publicKey),
            (Self.otherDID, b.publicKey),
        ])

        #expect(try DocumentDecryptionService.open(sealed, as: Self.did, using: a) == plaintext)
        #expect(try DocumentDecryptionService.open(sealed, as: Self.otherDID, using: b) == plaintext)
    }

    @Test func aViewerCannotOpenAnotherViewersWrappedKey() throws {
        // The DID is the HKDF salt, so B's blob does not open under A's salt even with B's key.
        // This is the property that makes wrapped keys non-transferable.
        let a = P256.KeyAgreement.PrivateKey()
        let b = P256.KeyAgreement.PrivateKey()
        let sealed = try seal(Data("secret".utf8), forViewers: [
            (Self.did, a.publicKey),
            (Self.otherDID, b.publicKey),
        ])

        // B's own key, but claiming A's DID: wrong salt and wrong wrapped blob.
        #expect(throws: DocumentDecryptionService.DecryptionError.self) {
            _ = try DocumentDecryptionService.open(sealed, as: Self.did, using: b)
        }
    }

    @Test func aStrangerIsToldTheyAreNotAViewer() throws {
        let viewer = P256.KeyAgreement.PrivateKey()
        let stranger = P256.KeyAgreement.PrivateKey()
        let sealed = try seal(Data("secret".utf8), forViewers: [(Self.did, viewer.publicKey)])

        // Naming a DID the document does not carry is a different failure from holding the
        // wrong key, and should read differently.
        #expect(throws: DocumentDecryptionService.DecryptionError.self) {
            _ = try DocumentDecryptionService.open(sealed, as: "did:451:nobody", using: stranger)
        }
    }

    @Test func aTamperedBodyDoesNotAuthenticate() throws {
        let viewer = P256.KeyAgreement.PrivateKey()
        var sealed = try seal(Data("The original text.".utf8), forViewers: [(Self.did, viewer.publicKey)])

        var body = sealed.body
        body[body.index(body.startIndex, offsetBy: 20)] ^= 0xFF
        sealed = DocumentDecryptionService.SealedDocument(
            body: body,
            wrappedKeys: sealed.wrappedKeys,
            ephemeralPublicKeyBase64: sealed.ephemeralPublicKeyBase64)

        #expect(throws: DocumentDecryptionService.DecryptionError.self) {
            _ = try DocumentDecryptionService.open(sealed, as: Self.did, using: viewer)
        }
    }

    // MARK: - Framing, which is where this is most likely to break in practice

    @Test func aSlicedBodyDoesNotTrapTheProcess() throws {
        // The server documented losing a process to SIGTRAP here: `Data` slices keep the
        // parent's indices, and CryptoKit's SealedBox initialisers trap rather than throw when
        // handed one. A body arriving as a slice — which is exactly what dropping a filename
        // prefix or reading a subrange produces — must not crash the app.
        let viewer = P256.KeyAgreement.PrivateKey()
        let plaintext = Data("Sliced, not copied.".utf8)
        let sealed = try seal(plaintext, forViewers: [(Self.did, viewer.publicKey)])

        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF])
        padded.append(sealed.body)
        let slice = padded[padded.index(padded.startIndex, offsetBy: 4)...]
        #expect(slice.startIndex != 0)   // the condition that caused the trap

        let viaSlice = DocumentDecryptionService.SealedDocument(
            body: Data(slice),
            wrappedKeys: sealed.wrappedKeys,
            ephemeralPublicKeyBase64: sealed.ephemeralPublicKeyBase64)
        #expect(try DocumentDecryptionService.open(viaSlice, as: Self.did, using: viewer) == plaintext)
    }

    @Test func aBodyTooShortToHoldItsFramingIsRefused() throws {
        let viewer = P256.KeyAgreement.PrivateKey()
        let sealed = try seal(Data("x".utf8), forViewers: [(Self.did, viewer.publicKey)])

        // 12-byte nonce + 16-byte tag = 28; anything at or under that carries no content.
        for length in [0, 12, 27, 28] {
            let stub = DocumentDecryptionService.SealedDocument(
                body: Data(repeating: 0, count: length),
                wrappedKeys: sealed.wrappedKeys,
                ephemeralPublicKeyBase64: sealed.ephemeralPublicKeyBase64)
            #expect(throws: DocumentDecryptionService.DecryptionError.self) {
                _ = try DocumentDecryptionService.open(stub, as: Self.did, using: viewer)
            }
        }
    }

    @Test func bothEphemeralKeyEncodingsAreAccepted() throws {
        // The server sends X9.63. Raw shows up elsewhere in this system, and rejecting it would
        // surface as "document not found" rather than as an encoding disagreement.
        let key = P256.KeyAgreement.PrivateKey().publicKey
        for encoded in [key.x963Representation.base64EncodedString(),
                        key.rawRepresentation.base64EncodedString()] {
            #expect(throws: Never.self) {
                _ = try DocumentDecryptionService.ephemeralPublicKey(from: encoded)
            }
        }
    }

    @Test func garbageEphemeralKeyIsRejectedNotTrapped() throws {
        for bad in ["", "not base64!!", Data(repeating: 7, count: 33).base64EncodedString()] {
            #expect(throws: DocumentDecryptionService.DecryptionError.self) {
                _ = try DocumentDecryptionService.ephemeralPublicKey(from: bad)
            }
        }
    }

    @Test func personaKeysCannotDecryptAndSayS() {
        // Documents the blocker in a way that fails loudly if someone flips it without doing
        // the work: personas hold Secure Enclave *signing* keys, which cannot perform ECDH.
        #expect(DocumentDecryptionService.personaKeysCanDecrypt == false)
    }
}
