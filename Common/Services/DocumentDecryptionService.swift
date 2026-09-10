//
//  DocumentDecryptionService.swift
//  451Clients
//
//  Opens a document the server sealed for a named viewer.
//
//  ── The scheme ─────────────────────────────────────────────────────────────────────────
//
//  Standard ECIES, mirroring `DocumentEncryptionService` on the server. One ephemeral P-256
//  key pair per document; for each named viewer, an ECDH agreement between that ephemeral key
//  and the viewer's public key, HKDF to a wrapping key, and the document key sealed under it
//  with ChaCha20-Poly1305.
//
//      shared      = ECDH(viewerPrivate, ephemeralPublic)
//      wrappingKey = HKDF-SHA256(shared, salt: <did>, info: "451-document-key-wrap-v1", 32)
//      documentKey = ChaChaPoly.open(wrappedKeys[did], using: wrappingKey)
//      plaintext   = ChaChaPoly.open(storedBody, using: documentKey)
//
//  The DID is the HKDF salt, so a sealed key is bound to one viewer and is not transferable
//  even if one viewer's blob is substituted for another's.
//
//  Stored bodies are `nonce ‖ ciphertext ‖ tag` — 12 bytes, then the body, then 16 — which is
//  exactly CryptoKit's `ChaChaPoly.SealedBox.combined` layout. The wrapped key blobs are in
//  that same combined form and are self-contained.
//
//  ── Verification status ────────────────────────────────────────────────────────────────
//
//  Tested for round-trip and for the framing, but NOT yet against a payload produced by the
//  server. Both sides being Foundation/CryptoKit and following the same written scheme is not
//  proof they agree — a shared misreading produces two implementations that round-trip
//  perfectly with each other and with nobody else. What would settle it is either fixed
//  vectors from the server's implementation or one live publish-and-open against explore.
//  Until then treat "the tests pass" as internal consistency only.
//
//  ── What is not wired, and why it cannot be yet ────────────────────────────────────────
//
//  Nothing here can be called with a persona's key. See `viewerAgreementKey` below: personas
//  hold `SecureEnclave.P256.Signing.PrivateKey`, which cannot perform ECDH, and the private
//  half never leaves the Enclave to be reinterpreted. This service therefore takes a
//  `P256.KeyAgreement.PrivateKey` and leaves the question of where one comes from to whoever
//  resolves that.
//

import Foundation
import CryptoKit

public enum DocumentDecryptionService {

    /// Matches `DocumentEncryptionService.algorithmIdentifier` on the server.
    public static let algorithmIdentifier = "ECIES-P256-HKDF-SHA256+ChaCha20-Poly1305"

    private static let hkdfInfo = Data("451-document-key-wrap-v1".utf8)
    private static let nonceLength = 12
    private static let tagLength = 16

    public enum DecryptionError: Error, CustomStringConvertible {
        case notAViewer(String)
        case malformed(String)
        case wrongKey(String)

        public var description: String {
            switch self {
            case .notAViewer(let did):
                return "This document is not sealed for \(did). It carries no wrapped key for "
                    + "that DID, which means the publisher did not name it as a viewer."
            case .malformed(let what):
                return "Malformed sealed document: \(what)."
            case .wrongKey(let what):
                return "\(what) — the key does not open this document. Either the wrong persona "
                    + "is being used, or the payload was not sealed by the scheme this expects."
            }
        }
    }

    /// A sealed document as it comes off the wire.
    public struct SealedDocument {
        /// The stored body: `nonce ‖ ciphertext ‖ tag`.
        public let body: Data
        /// DID → base64 of the wrapped document key, in ChaChaPoly combined form.
        public let wrappedKeys: [String: String]
        /// Base64 of the per-document ephemeral public key. X9.63 from the server; raw is
        /// accepted too, since personas publish keys in both forms.
        public let ephemeralPublicKeyBase64: String

        public init(body: Data, wrappedKeys: [String: String], ephemeralPublicKeyBase64: String) {
            self.body = body
            self.wrappedKeys = wrappedKeys
            self.ephemeralPublicKeyBase64 = ephemeralPublicKeyBase64
        }
    }

    // MARK: - Opening

    /// Recovers the plaintext for `did`, using that viewer's own key-agreement private key.
    public static func open(
        _ sealed: SealedDocument,
        as did: String,
        using viewerPrivateKey: P256.KeyAgreement.PrivateKey
    ) throws -> Data {
        let documentKey = try unwrapDocumentKey(
            from: sealed,
            as: did,
            using: viewerPrivateKey
        )

        // 12-byte nonce, then ciphertext, then a 16-byte tag. A body that cannot hold both
        // framing pieces plus a byte of content is not one of ours.
        guard sealed.body.count > nonceLength + tagLength else {
            throw DecryptionError.malformed(
                "body is \(sealed.body.count) bytes, too short to hold a nonce and a tag")
        }

        // Rebuilt as one contiguous, zero-based buffer rather than passed as slices.
        //
        // This is not tidiness. `Data` slices keep the parent's indices, so a slice starting at
        // byte 12 has `startIndex == 12`, and CryptoKit's SealedBox initialisers *trap* on that
        // rather than throwing — the process dies with SIGTRAP where a thrown error belonged.
        // The server hit exactly this and documented it; the same shape would crash the app.
        var combined = Data()
        combined.reserveCapacity(sealed.body.count)
        combined.append(contentsOf: sealed.body)

        guard let box = try? ChaChaPoly.SealedBox(combined: combined) else {
            throw DecryptionError.malformed("body is not a well-formed sealed box")
        }
        do {
            return try ChaChaPoly.open(box, using: documentKey)
        } catch {
            throw DecryptionError.wrongKey("The document body did not authenticate")
        }
    }

    /// Unwraps just the document key. Separate so the key-agreement half can be exercised
    /// without a body, which is what most failures are actually about.
    static func unwrapDocumentKey(
        from sealed: SealedDocument,
        as did: String,
        using viewerPrivateKey: P256.KeyAgreement.PrivateKey
    ) throws -> SymmetricKey {
        guard let wrappedBase64 = sealed.wrappedKeys[did] else {
            throw DecryptionError.notAViewer(did)
        }
        guard let wrapped = Data(base64Encoded: wrappedBase64) else {
            throw DecryptionError.malformed("wrapped key for \(did) is not base64")
        }

        let ephemeral = try ephemeralPublicKey(from: sealed.ephemeralPublicKeyBase64)
        let shared = try viewerPrivateKey.sharedSecretFromKeyAgreement(with: ephemeral)

        // The DID is the salt. Binding it here is what stops one viewer's wrapped key being
        // opened as another's.
        let wrappingKey = shared.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: Data(did.utf8),
            sharedInfo: hkdfInfo,
            outputByteCount: 32
        )

        guard let box = try? ChaChaPoly.SealedBox(combined: wrapped) else {
            throw DecryptionError.malformed("wrapped key for \(did) is not a sealed box")
        }
        let keyBytes: Data
        do {
            keyBytes = try ChaChaPoly.open(box, using: wrappingKey)
        } catch {
            throw DecryptionError.wrongKey("The wrapped document key did not authenticate")
        }
        guard keyBytes.count == 32 else {
            throw DecryptionError.malformed("document key is \(keyBytes.count) bytes, expected 32")
        }
        return SymmetricKey(data: keyBytes)
    }

    /// The server sends X9.63 (65 bytes, `0x04`-prefixed); raw (64 bytes) is accepted too
    /// because both forms appear in this system and rejecting one reads as a missing document
    /// rather than an encoding disagreement.
    static func ephemeralPublicKey(from base64: String) throws -> P256.KeyAgreement.PublicKey {
        guard let data = Data(base64Encoded: base64) else {
            throw DecryptionError.malformed("ephemeral public key is not base64")
        }
        if let key = try? P256.KeyAgreement.PublicKey(x963Representation: data) { return key }
        if let key = try? P256.KeyAgreement.PublicKey(rawRepresentation: data) { return key }
        throw DecryptionError.malformed(
            "ephemeral public key is \(data.count) bytes and is neither X9.63 nor raw P-256")
    }

    // MARK: - The key a viewer would need

    /// Why no persona can call `open` yet.
    ///
    /// The server seals to the P-256 public key a persona publishes, on the stated reasoning
    /// that "personas publish a P-256 key used for signatures; the same curve point serves for
    /// ECDH". That holds for a software key — the same scalar can be reinterpreted. It does not
    /// hold here.
    ///
    /// `SecureEnclaveKeyStore.createKey` makes a `SecureEnclave.P256.Signing.PrivateKey`.
    /// CryptoKit models Enclave signing and key-agreement keys as separate types, only the
    /// latter has `sharedSecretFromKeyAgreement(with:)`, and the private half never leaves the
    /// Enclave to be reinterpreted as the other. So a document sealed to a persona's published
    /// signing key cannot be opened on the device that holds that persona.
    ///
    /// The failure distribution is the bad way round: `SecureEnclaveKeyStore` falls back to a
    /// software `P256.Signing.PrivateKey` on the simulator and when the Enclave is
    /// unavailable, and a software key *can* be reinterpreted for agreement. So this would
    /// work in the simulator and fail on real hardware.
    ///
    /// Resolving it is a protocol question, not a client fix — the likely shape is a second,
    /// key-agreement keypair per persona (`SecureEnclave.P256.KeyAgreement.PrivateKey`, which
    /// the Enclave does support), published alongside the signing key so the server knows which
    /// to seal to. That changes persona creation and the persona record, so it needs agreeing
    /// before it is built.
    public static var personaKeysCanDecrypt: Bool { false }
}
