//
//  RequestSealer.swift
//  451Clients
//
//  Seals a signing request on the author's device and opens it on a signer's (SIGNING.md §3.1,
//  §3.6). The server never sees plaintext.
//
//      K            = 32 random bytes
//      content      = ChaChaPoly.seal(plaintext, K).combined
//      meta         = ChaChaPoly.seal(canonical(SealedMeta), K).combined
//      per recipient: (shared, encapsulation) = ML-KEM-768.encapsulate(sealingKey[did])
//                     wrappingKey = HKDF-SHA256(shared, salt: did, info: "451-document-key-wrap-v2", 32)
//                     keys[did]   = { encapsulation, wrapped: ChaChaPoly.seal(K, wrappingKey).combined }
//      documentHash = "sha256:" + hex(SHA-256(plaintext))
//
//  Opening reuses `DocumentDecryptionService`'s unwrap, so there is one implementation of the
//  key-wrap scheme in the clients, and the live tests check it against the server's.
//

import CryptoKit
import Foundation

extension Publish451 {
    public struct SealedRequest {
        public let content: Data
        public let meta: Data
        /// DID → the JSON of its `SealedKey`.
        public let keys: [String: Data]
        public let documentHash: String
        public let size: Int
    }

    /// A request opened on the signer's device, with its hash already checked.
    public struct OpenedRequest {
        public let record: RequestRecord
        public let document: Data
        public let meta: SealedMeta
    }

    public enum RequestSealer {
        static let hkdfInfo = Data("451-document-key-wrap-v2".utf8)

        public static func documentHash(_ plaintext: Data) -> String { "sha256:" + Publish451.sha256Hex(plaintext) }

        /// Seals the document and its meta to every recipient: each signer and the author.
        public static func seal(_ plaintext: Data, meta: SealedMeta,
                                to recipients: [String: MLKEM768.PublicKey]) throws -> SealedRequest {
            let k = SymmetricKey(size: .bits256)
            let content = try ChaChaPoly.seal(plaintext, using: k).combined
            let metaBox = try ChaChaPoly.seal(try CanonicalJSON.encode(meta), using: k).combined
            let kBytes = k.withUnsafeBytes { Data($0) }
            var keys: [String: Data] = [:]
            for (did, publicKey) in recipients {
                let r = try publicKey.encapsulate()
                let wrapping = HKDF<SHA256>.deriveKey(inputKeyMaterial: r.sharedSecret, salt: Data(did.utf8),
                                                      info: hkdfInfo, outputByteCount: 32)
                let wrapped = try ChaChaPoly.seal(kBytes, using: wrapping).combined
                keys[did] = try JSONEncoder().encode(SealedKey(encapsulation: r.encapsulated.base64EncodedString(),
                                                               wrapped: wrapped.base64EncodedString()))
            }
            return SealedRequest(content: content, meta: metaBox, keys: keys,
                                 documentHash: documentHash(plaintext), size: plaintext.count)
        }

        /// Opens a request as `did`, and refuses a document whose hash isn't the manifest's.
        public static func open(_ record: RequestRecord, content: Data, meta: Data, key: Data,
                                as did: String, using sealingKey: any SealingKey) throws -> OpenedRequest {
            guard let sk = try? JSONDecoder().decode(SealedKey.self, from: key) else {
                throw Failure.malformed("the sealed key for \(did) is not {encapsulation, wrapped}")
            }
            let sealed = DocumentDecryptionService.SealedDocument(
                body: content, wrappedKeys: [did: sk.wrapped], encapsulations: [did: sk.encapsulation])
            // One decapsulation opens both files.
            let k = try DocumentDecryptionService.unwrapDocumentKey(from: sealed, as: did, using: sealingKey)
            let document = try openBox(content, with: k, what: "content.sealed")

            let actual = documentHash(document)
            guard actual == record.manifest.documentHash else {
                throw Failure.documentMismatch(expected: record.manifest.documentHash, actual: actual)
            }
            let metaPlain = try openBox(meta, with: k, what: "meta.sealed")
            guard let m = try? JSONDecoder().decode(SealedMeta.self, from: metaPlain) else {
                throw Failure.malformed("meta.sealed is not {title, note, consentText?}")
            }
            return OpenedRequest(record: record, document: document, meta: m)
        }

        static func openBox(_ data: Data, with k: SymmetricKey, what: String) throws -> Data {
            // A contiguous, zero-based copy: CryptoKit's SealedBox traps on a Data slice
            // (STATUS_2026-09-11 §5).
            var combined = Data()
            combined.append(contentsOf: data)
            guard combined.count > Publish451.sealOverhead, let box = try? ChaChaPoly.SealedBox(combined: combined) else {
                throw Failure.malformed("\(what) is not a sealed box")
            }
            do { return try ChaChaPoly.open(box, using: k) } catch {
                throw Failure.malformed("\(what) did not authenticate under the document key")
            }
        }
    }
}
