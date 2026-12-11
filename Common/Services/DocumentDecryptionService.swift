//
//  DocumentDecryptionService.swift
//  451Clients
//
//  Opens a document the server sealed for a named viewer.
//
//  ── The scheme ─────────────────────────────────────────────────────────────────────────
//
//  Post-quantum KEM-then-wrap, mirroring `DocumentEncryptionService` on the server. For each
//  named viewer the server encapsulates to that viewer's published ML-KEM-768 key, runs HKDF
//  over the resulting shared secret to a wrapping key, and seals the document key under it
//  with ChaCha20-Poly1305.
//
//      shared      = ML-KEM-768.decapsulate(encapsulations[did])
//      wrappingKey = HKDF-SHA256(shared, salt: <did>, info: "451-document-key-wrap-v2", 32)
//      documentKey = ChaChaPoly.open(wrappedKeys[did], using: wrappingKey)
//      plaintext   = ChaChaPoly.open(storedBody, using: documentKey)
//
//  The DID is the HKDF salt, so a sealed key is bound to one viewer and is not transferable
//  even if one viewer's blob is substituted for another's.
//
//  Note the shape change from the P-256 ECIES scheme this replaces. ECDH let one ephemeral
//  public key serve every viewer; a KEM does not. Encapsulation is per-recipient, so there is
//  one ciphertext per viewer rather than one ephemeral key per document, and `encapsulations`
//  replaces the old single `ephemeralPublicKey`.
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
//  ── Why this can now be called with a persona's key ───────────────────────────────────
//
//  It previously could not. The old scheme sealed to the P-256 key a persona published for
//  signatures, on the reasoning that the same curve point also serves for ECDH — which holds
//  for a software key but not for an Enclave signing key, whose private half never leaves the
//  hardware to be reinterpreted. So a document sealed to a persona could not be opened on the
//  device holding that persona, and it failed on real hardware while working in the simulator.
//
//  Personas now hold a dedicated `SecureEnclave.MLKEM768.PrivateKey` alongside their signing
//  key, and decapsulation runs inside the Enclave. `open(_:as:)` resolves it from the key
//  store, so a viewer needs nothing but their own DID.
//

import Foundation
import CryptoKit

public enum DocumentDecryptionService {

    /// Matches `DocumentEncryptionService.algorithmIdentifier` on the server.
    public static let algorithmIdentifier = "MLKEM768-HKDF-SHA256+ChaCha20-Poly1305"

    /// Bumped to v2 with the move off ECDH: the same label over a different shared-secret
    /// construction would let a v1 and a v2 implementation derive silently different keys.
    private static let hkdfInfo = Data("451-document-key-wrap-v2".utf8)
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
        /// DID → base64 of the ML-KEM-768 ciphertext encapsulated to that viewer's sealing
        /// key. One per viewer, not one per document: see the note in the file header.
        public let encapsulations: [String: String]

        public init(body: Data, wrappedKeys: [String: String], encapsulations: [String: String]) {
            self.body = body
            self.wrappedKeys = wrappedKeys
            self.encapsulations = encapsulations
        }
    }

    // MARK: - Opening

    /// Recovers the plaintext for `did`, resolving that persona's sealing key from the
    /// key store. This is the call a viewer makes; it needs nothing but their own DID.
    public static func open(_ sealed: SealedDocument, as did: String) throws -> Data {
        try open(sealed, as: did, using: try SecureEnclaveKeyStore.loadSealingKey(for: did))
    }

    /// Recovers the plaintext for `did`, using that viewer's own sealing private key.
    /// Takes the key explicitly so the scheme can be exercised against fixed vectors.
    public static func open(
        _ sealed: SealedDocument,
        as did: String,
        using viewerPrivateKey: any SealingKey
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
        using viewerPrivateKey: any SealingKey
    ) throws -> SymmetricKey {
        guard let wrappedBase64 = sealed.wrappedKeys[did] else {
            throw DecryptionError.notAViewer(did)
        }
        guard let wrapped = Data(base64Encoded: wrappedBase64) else {
            throw DecryptionError.malformed("wrapped key for \(did) is not base64")
        }

        // A viewer with a wrapped key but no encapsulation is a malformed payload rather than
        // a non-viewer: the publisher named them, then failed to seal to them.
        guard let encapsulatedBase64 = sealed.encapsulations[did] else {
            throw DecryptionError.malformed(
                "\(did) has a wrapped key but no ML-KEM encapsulation")
        }
        guard let encapsulated = Data(base64Encoded: encapsulatedBase64) else {
            throw DecryptionError.malformed("encapsulation for \(did) is not base64")
        }

        let shared: SymmetricKey
        do {
            shared = try viewerPrivateKey.sharedSecret(fromEncapsulated: encapsulated)
        } catch {
            throw DecryptionError.wrongKey(
                "The ML-KEM ciphertext for \(did) did not decapsulate")
        }

        // The DID is the salt. Binding it here is what stops one viewer's wrapped key being
        // opened as another's.
        let wrappingKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: shared,
            salt: Data(did.utf8),
            info: hkdfInfo,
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

    /// A viewer's published sealing key, as it appears in the persona record.
    static func sealingPublicKey(from base64: String) throws -> MLKEM768.PublicKey {
        guard let data = Data(base64Encoded: base64) else {
            throw DecryptionError.malformed("sealing public key is not base64")
        }
        guard let key = try? MLKEM768.PublicKey(rawRepresentation: data) else {
            throw DecryptionError.malformed(
                "sealing public key is \(data.count) bytes, not an ML-KEM-768 public key")
        }
        return key
    }

    // MARK: - The key a viewer needs

    /// Whether a persona holds a key that can open documents sealed to it.
    ///
    /// This was `false` for the whole life of the P-256 scheme, and not by oversight: the
    /// server sealed to the key a persona published for signatures, on the reasoning that the
    /// same curve point also serves for ECDH. That holds for a software key, whose scalar can
    /// be reinterpreted, and not for an Enclave signing key, whose private half never leaves
    /// the hardware. The failure landed the wrong way round — it worked in the simulator and
    /// failed on real devices.
    ///
    /// Personas now hold a dedicated `SecureEnclave.MLKEM768.PrivateKey` created alongside the
    /// signing key, so the capability is real rather than asserted. Checked per persona because
    /// one created before the post-quantum migration has no sealing key at all.
    public static func personaKeysCanDecrypt(_ did: String) -> Bool {
        SecureEnclaveKeyStore.sealingKeyExists(for: did)
    }
}
