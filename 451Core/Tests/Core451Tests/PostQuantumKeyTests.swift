import XCTest
import CryptoKit
@testable import Core451

/// Covers the post-quantum signing and sealing schemes.
///
/// The sealing half matters most. `DocumentDecryptionService` has no server
/// counterpart yet, and its own header warns that two implementations following
/// the same prose can round-trip perfectly with each other and with nobody else.
/// So `seal` below is written as the server's side of the scheme — encapsulate,
/// HKDF, wrap — rather than by calling the client's own code backwards. It is a
/// readable spec for whoever writes `DocumentEncryptionService`, and it fails if
/// the client drifts from it.
final class PostQuantumKeyTests: XCTestCase {

    // MARK: - Signing

    func testSigningKeyProtocolRoundTripsThroughASoftwareMLDSAKey() throws {
        let key = try MLDSA65.PrivateKey()
        let message = Data("451-DOMAIN-CLAIM-V2:did:451:abc:example.com:nonce".utf8)

        let signature = try key.signatureBytes(for: message)

        XCTAssertEqual(key.algorithm, .mldsa65)
        XCTAssertTrue(key.signingPublicKey.isValidSignature(signature, for: message))
    }

    func testSignatureDoesNotVerifyOverDifferentBytes() throws {
        let key = try MLDSA65.PrivateKey()
        let signature = try key.signatureBytes(for: Data("one".utf8))

        XCTAssertFalse(key.signingPublicKey.isValidSignature(signature, for: Data("two".utf8)))
    }

    func testSignatureDoesNotVerifyUnderAnotherPersonaKey() throws {
        let mine = try MLDSA65.PrivateKey()
        let theirs = try MLDSA65.PrivateKey()
        let message = Data("attestation".utf8)

        let signature = try mine.signatureBytes(for: message)

        XCTAssertFalse(theirs.publicKey.isValidSignature(signature, for: message))
    }

    /// The on-wire identifier is what tells a verifier how to read the bytes, so
    /// it is pinned rather than left to whatever the enum case is renamed to.
    func testAlgorithmIdentifiersArePinned() {
        XCTAssertEqual(SignatureAlgorithm.mldsa65.rawValue, "ML-DSA-65")
        XCTAssertEqual(
            SignatureAlgorithm.mldsa65.verificationMethodType,
            "MlDsa65VerificationKey2026"
        )
        XCTAssertEqual(
            DocumentDecryptionService.algorithmIdentifier,
            "MLKEM768-HKDF-SHA256+ChaCha20-Poly1305"
        )
    }

    /// These raw values are persisted in the keychain, so renaming a case without
    /// a migration would make every existing key read back as unrecorded.
    func testKeyProtectionRawValuesArePinned() {
        XCTAssertEqual(KeyProtection.userPresence.rawValue, "userPresence")
        XCTAssertEqual(KeyProtection.none.rawValue, "none")
    }

    /// The regression that would silently undo "fail with information": a plain
    /// `localizedDescription` property is invisible through an `any Error`
    /// existential, so the refusal must arrive via `LocalizedError`. Without the
    /// conformance every one of these renders as "The operation couldn't be
    /// completed", and the named cause is thrown away on the way to the user.
    func testProtectionRefusalExplainsItselfThroughAnErrorExistential() {
        let reasons: [ProtectionFailure] = [
            .secureEnclaveUnavailable,
            .deviceAuthenticationUnavailable,
            .accessControlRejected,
            .enclaveKeyCreationRefused
        ]

        for reason in reasons {
            let error: any Error = SecureEnclaveKeyStoreError.protectionUnavailable(reason)
            let message = error.localizedDescription

            XCTAssertTrue(
                message.contains(reason.explanation),
                "\(reason.rawValue) must name its obstacle; got: \(message)"
            )
            XCTAssertFalse(
                message.contains("couldn\u{2019}t be completed"),
                "\(reason.rawValue) fell back to the generic NSError description"
            )
        }
    }

    /// Persisted as keychain bytes, same reasoning as KeyProtection.
    func testProtectionFailureRawValuesArePinned() {
        XCTAssertEqual(ProtectionFailure.secureEnclaveUnavailable.rawValue, "secureEnclaveUnavailable")
        XCTAssertEqual(ProtectionFailure.deviceAuthenticationUnavailable.rawValue, "deviceAuthenticationUnavailable")
        XCTAssertEqual(ProtectionFailure.accessControlRejected.rawValue, "accessControlRejected")
        XCTAssertEqual(ProtectionFailure.enclaveKeyCreationRefused.rawValue, "enclaveKeyCreationRefused")
    }

    // MARK: - Sealing

    /// The server's side of the scheme, written out so the client is checked
    /// against the documented construction rather than against itself.
    private func seal(
        _ plaintext: Data,
        to viewers: [String: MLKEM768.PublicKey]
    ) throws -> DocumentDecryptionService.SealedDocument {
        let documentKey = SymmetricKey(size: .bits256)
        let body = try ChaChaPoly.seal(plaintext, using: documentKey).combined

        var wrappedKeys: [String: String] = [:]
        var encapsulations: [String: String] = [:]

        for (did, publicKey) in viewers {
            let result = try publicKey.encapsulate()
            let wrappingKey = HKDF<SHA256>.deriveKey(
                inputKeyMaterial: result.sharedSecret,
                salt: Data(did.utf8),
                info: Data("451-document-key-wrap-v2".utf8),
                outputByteCount: 32
            )
            let wrapped = try ChaChaPoly.seal(
                documentKey.withUnsafeBytes { Data($0) },
                using: wrappingKey
            ).combined

            wrappedKeys[did] = wrapped.base64EncodedString()
            encapsulations[did] = result.encapsulated.base64EncodedString()
        }

        return DocumentDecryptionService.SealedDocument(
            body: body,
            wrappedKeys: wrappedKeys,
            encapsulations: encapsulations
        )
    }

    func testAViewerOpensADocumentSealedToThem() throws {
        let did = "did:451:a8k7m4p9n2q1x5z3"
        let viewerKey = try MLKEM768.PrivateKey()
        let plaintext = Data("the contract body".utf8)

        let sealed = try seal(plaintext, to: [did: viewerKey.publicKey])
        let opened = try DocumentDecryptionService.open(sealed, as: did, using: viewerKey)

        XCTAssertEqual(opened, plaintext)
    }

    func testEachNamedViewerOpensTheSameDocument() throws {
        let alice = "did:451:alice"
        let bob = "did:451:bob"
        let aliceKey = try MLKEM768.PrivateKey()
        let bobKey = try MLKEM768.PrivateKey()
        let plaintext = Data("two viewers, one body".utf8)

        let sealed = try seal(plaintext, to: [
            alice: aliceKey.publicKey,
            bob: bobKey.publicKey
        ])

        XCTAssertEqual(try DocumentDecryptionService.open(sealed, as: alice, using: aliceKey), plaintext)
        XCTAssertEqual(try DocumentDecryptionService.open(sealed, as: bob, using: bobKey), plaintext)
    }

    func testANonViewerIsToldTheyWereNotNamed() throws {
        let viewerKey = try MLKEM768.PrivateKey()
        let strangerKey = try MLKEM768.PrivateKey()

        let sealed = try seal(Data("body".utf8), to: ["did:451:named": viewerKey.publicKey])

        XCTAssertThrowsError(
            try DocumentDecryptionService.open(sealed, as: "did:451:stranger", using: strangerKey)
        ) { error in
            guard case DocumentDecryptionService.DecryptionError.notAViewer = error else {
                return XCTFail("expected notAViewer, got \(error)")
            }
        }
    }

    /// The DID is the HKDF salt precisely so this fails. Alice's wrapped key and
    /// encapsulation, relabelled as Bob's, must not open under Bob's key.
    func testOneViewersWrappedKeyCannotBeOpenedAsAnother() throws {
        let alice = "did:451:alice"
        let bob = "did:451:bob"
        let aliceKey = try MLKEM768.PrivateKey()
        let bobKey = try MLKEM768.PrivateKey()

        let sealed = try seal(Data("body".utf8), to: [
            alice: aliceKey.publicKey,
            bob: bobKey.publicKey
        ])

        let substituted = DocumentDecryptionService.SealedDocument(
            body: sealed.body,
            wrappedKeys: [bob: sealed.wrappedKeys[alice]!],
            encapsulations: [bob: sealed.encapsulations[alice]!]
        )

        XCTAssertThrowsError(
            try DocumentDecryptionService.open(substituted, as: bob, using: bobKey)
        )
    }

    /// A viewer named in `wrappedKeys` but absent from `encapsulations` is a
    /// malformed payload, not a stranger — the distinction is what tells a
    /// publisher they sealed the document wrong.
    func testAWrappedKeyWithoutAnEncapsulationIsMalformed() throws {
        let did = "did:451:named"
        let viewerKey = try MLKEM768.PrivateKey()

        let sealed = try seal(Data("body".utf8), to: [did: viewerKey.publicKey])
        let stripped = DocumentDecryptionService.SealedDocument(
            body: sealed.body,
            wrappedKeys: sealed.wrappedKeys,
            encapsulations: [:]
        )

        XCTAssertThrowsError(
            try DocumentDecryptionService.open(stripped, as: did, using: viewerKey)
        ) { error in
            guard case DocumentDecryptionService.DecryptionError.malformed = error else {
                return XCTFail("expected malformed, got \(error)")
            }
        }
    }

    func testATamperedBodyDoesNotAuthenticate() throws {
        let did = "did:451:named"
        let viewerKey = try MLKEM768.PrivateKey()
        let sealed = try seal(Data("The original text.".utf8), to: [did: viewerKey.publicKey])

        var body = sealed.body
        body[body.index(body.startIndex, offsetBy: 20)] ^= 0xFF
        let tampered = DocumentDecryptionService.SealedDocument(
            body: body,
            wrappedKeys: sealed.wrappedKeys,
            encapsulations: sealed.encapsulations
        )

        XCTAssertThrowsError(
            try DocumentDecryptionService.open(tampered, as: did, using: viewerKey)
        )
    }

    // MARK: - Framing, which is where this is most likely to break in practice

    /// The server documented losing a process to SIGTRAP here: `Data` slices keep
    /// the parent's indices, and CryptoKit's SealedBox initialisers trap rather
    /// than throw when handed one. A body arriving as a slice — exactly what
    /// dropping a prefix or reading a subrange produces — must not crash the app.
    ///
    /// This is what the explicit re-copy in `open` defends against, and nothing
    /// else exercises it.
    func testASlicedBodyDoesNotTrapTheProcess() throws {
        let did = "did:451:named"
        let viewerKey = try MLKEM768.PrivateKey()
        let plaintext = Data("Sliced, not copied.".utf8)
        let sealed = try seal(plaintext, to: [did: viewerKey.publicKey])

        var padded = Data([0xDE, 0xAD, 0xBE, 0xEF])
        padded.append(sealed.body)
        let slice = padded[padded.index(padded.startIndex, offsetBy: 4)...]
        XCTAssertNotEqual(slice.startIndex, 0, "the condition that caused the trap")

        let viaSlice = DocumentDecryptionService.SealedDocument(
            body: Data(slice),
            wrappedKeys: sealed.wrappedKeys,
            encapsulations: sealed.encapsulations
        )

        XCTAssertEqual(
            try DocumentDecryptionService.open(viaSlice, as: did, using: viewerKey),
            plaintext
        )
    }

    /// 12-byte nonce + 16-byte tag = 28; anything at or under that carries no
    /// content. Checked at the boundary rather than at one arbitrary short length.
    func testABodyTooShortToHoldItsFramingIsRefused() throws {
        let did = "did:451:named"
        let viewerKey = try MLKEM768.PrivateKey()
        let sealed = try seal(Data("x".utf8), to: [did: viewerKey.publicKey])

        for length in [0, 12, 27, 28] {
            let stub = DocumentDecryptionService.SealedDocument(
                body: Data(repeating: 0, count: length),
                wrappedKeys: sealed.wrappedKeys,
                encapsulations: sealed.encapsulations
            )
            XCTAssertThrowsError(
                try DocumentDecryptionService.open(stub, as: did, using: viewerKey),
                "a \(length)-byte body must be refused"
            ) { error in
                guard case DocumentDecryptionService.DecryptionError.malformed = error else {
                    return XCTFail("expected malformed for \(length) bytes, got \(error)")
                }
            }
        }
    }

    /// Garbage where a sealing key belongs must be rejected, not trapped. The
    /// ML-KEM initialiser is strict about length, and "not base64" has to fail the
    /// same way as "right length, wrong bytes".
    func testGarbageSealingPublicKeyIsRejectedNotTrapped() {
        for bad in ["", "not base64!!", Data(repeating: 7, count: 33).base64EncodedString()] {
            XCTAssertThrowsError(try DocumentDecryptionService.sealingPublicKey(from: bad)) { error in
                guard case DocumentDecryptionService.DecryptionError.malformed = error else {
                    return XCTFail("expected malformed for \(bad.debugDescription), got \(error)")
                }
            }
        }
    }

    /// Garbage where an encapsulation belongs reaches CryptoKit's decapsulate,
    /// which must surface as a thrown wrongKey rather than taking the process down.
    func testGarbageEncapsulationIsRejectedNotTrapped() throws {
        let did = "did:451:named"
        let viewerKey = try MLKEM768.PrivateKey()
        let sealed = try seal(Data("body".utf8), to: [did: viewerKey.publicKey])

        for bad in ["", "not base64!!", Data(repeating: 7, count: 1088).base64EncodedString()] {
            let corrupt = DocumentDecryptionService.SealedDocument(
                body: sealed.body,
                wrappedKeys: sealed.wrappedKeys,
                encapsulations: [did: bad]
            )
            XCTAssertThrowsError(
                try DocumentDecryptionService.open(corrupt, as: did, using: viewerKey),
                "encapsulation \(bad.debugDescription) must be refused"
            )
        }
    }

    // MARK: - Sizes
    //
    // These are the numbers that broke the domain-claim flow: an ML-DSA-65
    // signature does not fit a DNS TXT record. Pinned so a parameter change
    // (ML-DSA-87, ML-KEM-1024) shows up as a failing size expectation rather
    // than as a transport that quietly stops working.

    func testKeyAndSignatureSizesAreWhatTheTransportsAssume() throws {
        let signing = try MLDSA65.PrivateKey()
        let sealing = try MLKEM768.PrivateKey()

        XCTAssertEqual(try signing.signatureBytes(for: Data("m".utf8)).count, 3309)
        XCTAssertEqual(sealing.publicKey.rawRepresentation.count, 1184)
        XCTAssertEqual(try sealing.publicKey.encapsulate().encapsulated.count, 1088)
    }
}
