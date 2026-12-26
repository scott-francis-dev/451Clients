//
//  Publish451Wire.swift
//  451Clients
//
//  The wire format of Publish451's identity and signing routes, mirrored from the server
//  (`Publish451/Sources/Publish451/Signing/SigningModel.swift` and friends). Read
//  `Publish451/Documentation/SIGNING.md` before changing anything here.
//
//  Every signed message is built here, byte for byte as the server builds it, because the server
//  never takes a message from the client: it rebuilds it from what it stored and checks the
//  signature against that. A one-byte difference is a refused signature, so
//  `Publish451LiveTests` checks this file against a running server rather than against itself.
//

import CryptoKit
import Foundation

/// Namespace for Publish451's types, so they can't collide with the older S451-era models.
public enum Publish451 {
    public static let signatureAlgorithm = "ML-DSA-65"
    public static let roles = ["participant", "witness", "verifier"]
    /// ChaChaPoly's combined form adds a 12-byte nonce and a 16-byte tag.
    public static let sealOverhead = 28
    public static let maxLifetime: TimeInterval = 90 * 24 * 3600
}

// MARK: - Canonical JSON

extension Publish451 {
    /// The one serialisation anything signed is computed over: sorted keys, no whitespace, `/`
    /// unescaped, no floats. Matches the server's `CanonicalJSON`.
    public enum CanonicalJSON {
        public static func encode<T: Encodable>(_ value: T) throws -> Data {
            let e = JSONEncoder()
            e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try e.encode(value)
        }
    }

    static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func iso(_ d: Date) -> String { ISO8601DateFormatter().string(from: d) }
    static func parseISO(_ s: String) -> Date? { ISO8601DateFormatter().date(from: s) }

    /// A fresh request id: `did:451:` and a lower-case UUID.
    public static func newRequestId() -> String { "did:451:" + UUID().uuidString.lowercased() }
}

// MARK: - Identity

extension Publish451 {
    /// `personas/451/<id>/record.json`: what a persona publishes about itself.
    public struct PersonaRecord: Codable, Equatable {
        public var v: Int
        public var did: String
        public var displayName: String
        /// base64 of the raw ML-DSA-65 public key.
        public var signingKey: String
        /// base64 of the raw ML-KEM-768 public key.
        public var sealingKey: String
        public var createdAt: String

        public init(did: String, displayName: String, signingKey: MLDSA65.PublicKey,
                    sealingKey: MLKEM768.PublicKey, createdAt: Date = Date()) {
            self.v = 1
            self.did = did
            self.displayName = displayName
            self.signingKey = signingKey.rawRepresentation.base64EncodedString()
            self.sealingKey = sealingKey.rawRepresentation.base64EncodedString()
            self.createdAt = Publish451.iso(createdAt)
        }

        /// What the persona signs to publish this record.
        public func signedMessage() throws -> Data {
            Data("451-PERSONA-V1\n".utf8) + (try CanonicalJSON.encode(self))
        }

        public func signingPublicKey() throws -> MLDSA65.PublicKey {
            guard let d = Data(base64Encoded: signingKey) else { throw Publish451.Failure.malformed("signingKey is not base64") }
            return try MLDSA65.PublicKey(rawRepresentation: d)
        }

        public func sealingPublicKey() throws -> MLKEM768.PublicKey {
            guard let d = Data(base64Encoded: sealingKey) else { throw Publish451.Failure.malformed("sealingKey is not base64") }
            return try MLKEM768.PublicKey(rawRepresentation: d)
        }
    }

    public struct SignedPersona: Codable, Equatable {
        public var record: PersonaRecord
        public var signature: String
        public var algorithm: String
    }

    /// `GET /api/personas/:did`.
    public struct PersonaView: Codable, Equatable {
        public let record: PersonaRecord
        public let signature: String
        public let algorithm: String
        public let emailVerified: Bool

        /// The record's self-signature, checked here rather than taken on the server's word: a
        /// sealing key that didn't come from the persona would seal a document to someone else.
        public func verified() throws -> PersonaRecord {
            guard algorithm == Publish451.signatureAlgorithm,
                  let sig = Data(base64Encoded: signature),
                  try record.signingPublicKey().isValidSignature(sig, for: record.signedMessage()) else {
                throw Publish451.Failure.badSignature("the persona record for \(record.did) is not signed by its own key")
            }
            return record
        }
    }

    public struct SessionResponse: Codable {
        public let token: String
        public let did: String
        public let expiresAt: String
    }

    /// `451-AUTH-V1`: what a persona signs to authenticate one request.
    public static func authMessage(method: String, pathAndQuery: String, timestamp: String, body: Data) -> Data {
        Data("451-AUTH-V1\n\(method)\n\(pathAndQuery)\n\(timestamp)\n\(sha256Hex(body))".utf8)
    }
}

// MARK: - Signing requests

extension Publish451 {
    public struct SignerEntry: Codable, Equatable, Hashable {
        public var did: String
        public var role: String

        public init(did: String, role: String) {
            self.did = did
            self.role = role
        }
    }

    /// What the author signs and the server indexes. No title, note or content: those are sealed.
    public struct Manifest: Codable, Equatable {
        public var v: Int
        public var id: String
        public var author: String
        /// `sha256:<hex>` of the plaintext.
        public var documentHash: String
        public var contentType: String
        /// Plaintext bytes. The sealed body is this plus 28.
        public var size: Int
        public var signers: [SignerEntry]
        public var createdAt: String
        public var expiresAt: String

        // A publish (PUBLISHING.md §3) also carries these. All absent for a signing request, so a
        // request's canonical bytes, and every hash and signature over them, are as they were.

        /// `publish`, or absent for a signing request.
        public var kind: String?
        /// `world` (public once complete) or `named` (sealed to its roster).
        public var audience: String?
        /// `public` for `world`, `private` for `named`.
        public var accessrights: String?
        /// `451`: the server keeps it.
        public var custody: String?
        /// Named personas who may read a `named` document without signing it.
        public var readers: [String]?
        /// A `world` document's open metadata (`title`, `description`, ...).
        public var metadata: [String: String]?
        /// A `world` document's Wikidata concepts (`Q42`).
        public var concepts: [String]?

        public init(id: String, author: String, documentHash: String, contentType: String, size: Int,
                    signers: [SignerEntry], createdAt: String, expiresAt: String) {
            self.v = 1
            self.id = id
            self.author = author
            self.documentHash = documentHash
            self.contentType = contentType
            self.size = size
            self.signers = signers
            self.createdAt = createdAt
            self.expiresAt = expiresAt
        }

        /// A publish. `world` is `public`; `named` is `private`.
        public static func publish(id: String, author: String, documentHash: String, contentType: String, size: Int,
                                   audience: Audience, signers: [SignerEntry], readers: [String]? = nil,
                                   metadata: [String: String]? = nil, concepts: [String]? = nil,
                                   createdAt: String, expiresAt: String) -> Manifest {
            var m = Manifest(id: id, author: author, documentHash: documentHash, contentType: contentType, size: size,
                             signers: signers, createdAt: createdAt, expiresAt: expiresAt)
            m.kind = Publish451.publishKind
            m.audience = audience.rawValue
            m.accessrights = audience == .world ? "public" : "private"
            m.custody = "451"
            m.readers = readers
            m.metadata = metadata
            m.concepts = concepts
            return m
        }

        public var isPublish: Bool { kind == Publish451.publishKind }
        public var isWorld: Bool { isPublish && audience == Audience.world.rawValue }
        /// The author, the signers and a publish's named readers: everyone with a sealed key.
        public var roster: [String] { [author] + signers.map(\.did) + (readers ?? []) }

        public func canonical() throws -> Data { try CanonicalJSON.encode(self) }
        /// The author's signature: `451-REQUEST-V1` for a request, `451-PUBLISH-V1` for a publish,
        /// so neither passes for the other.
        public func requestMessage() throws -> Data {
            Data((isPublish ? "451-PUBLISH-V1\n" : "451-REQUEST-V1\n").utf8) + (try canonical())
        }
        /// Hex SHA-256 of the canonical manifest, which every signer's signature names.
        public func hash() throws -> String { sha256Hex(try canonical()) }
        public func role(of did: String) -> String? { signers.first { $0.did == did }?.role }
    }

    /// `451-SIGN-V1`: what a signer signs.
    public static func signMessage(manifestHash: String, documentHash: String, signer: String, role: String,
                                   answersHash: String?) -> Data {
        Data("""
            451-SIGN-V1
            request: \(manifestHash)
            document: \(documentHash)
            signer: \(signer)
            role: \(role)
            answers: \(answersHash ?? "none")
            """.utf8)
    }

    /// `451-DECLINE-V1`: what a signer signs to decline. Final for the request.
    public static func declineMessage(manifestHash: String, signer: String, role: String) -> Data {
        Data("""
            451-DECLINE-V1
            request: \(manifestHash)
            signer: \(signer)
            role: \(role)
            """.utf8)
    }

    /// `sha256:<hex>` of the canonical answers. The server sees only this; the answers go to the
    /// author sealed.
    public static func answersHash(_ answers: [String: String]) throws -> String {
        "sha256:" + sha256Hex(try CanonicalJSON.encode(answers))
    }

    public struct SignedManifest: Codable, Equatable {
        public var manifest: Manifest
        public var signature: String
        public var algorithm: String
    }

    public struct SignatureRecord: Codable, Equatable {
        public var did: String
        public var role: String
        public var signature: String
        public var algorithm: String
        public var answersHash: String?
        public var signedAt: String
    }

    public struct DeclineRecord: Codable, Equatable {
        public var did: String
        public var role: String
        public var signature: String
        public var algorithm: String
        public var declinedAt: String
    }

    public struct LedgerRef: Codable, Equatable {
        public var index: Int
        public var hash: String
    }

    /// A request as the server presents it: everything public about it, nothing sealed.
    public struct RequestRecord: Codable, Equatable {
        public var manifest: Manifest
        public var authorSignature: String
        public var algorithm: String
        public var manifestHash: String
        public var signatures: [SignatureRecord]
        public var declines: [DeclineRecord]
        public var completedAt: String?
        public var ledger: LedgerRef?
        /// A published document's revocation by its author. Final.
        public var revocation: Revocation?
        /// Where the revocation is on the ledger.
        public var revocationLedger: LedgerRef?

        public var isRevoked: Bool { revocation != nil }
        public var isDeclined: Bool { !declines.isEmpty }
        public var isComplete: Bool { completedAt != nil }
        public func hasSigned(_ did: String) -> Bool { signatures.contains { $0.did == did } }
    }

    /// `GET /api/signing/requests/:id` (or `/api/publish/documents/:id`): the record and
    /// short-lived links to its files.
    public struct RequestView: Codable {
        public struct Files: Codable {
            /// Sealed; for a `world` publish, the plaintext.
            public let content: String
            /// Absent for a `world` publish, whose metadata is open.
            public let meta: String?
            /// The caller's own sealed key. Absent for a `world` publish.
            public let key: String?
        }
        public let record: RequestRecord
        public let files: Files
        /// Where a `world` publish is public, once it is.
        public let publicURL: String?
        /// The document's access code, once its author has asked for one.
        public let accessCode: String?
    }

    /// One row of the inbox.
    public struct Summary: Codable, Equatable, Identifiable {
        public struct Signer: Codable, Equatable {
            public let did: String
            public let role: String
            public let signedAt: String?
            public let declinedAt: String?
        }
        public let id: String
        /// `publish`, or absent for a signing request.
        public let kind: String?
        public let author: String
        public let documentHash: String
        public let contentType: String
        public let size: Int
        public let createdAt: String
        public let expiresAt: String
        public let completedAt: String?
        public let declinedAt: String?
        public let signers: [Signer]
    }

    public enum Box: String, CaseIterable {
        case toSign = "to-sign"
        case signed
        case sent
    }

    public struct InboxResponse: Codable {
        public let did: String
        public let box: String
        public let requests: [Summary]
    }

    struct UploadFile: Codable {
        var kind: String
        var did: String?
        var size: Int
    }

    struct UploadRequest: Codable {
        var id: String
        var files: [UploadFile]
    }

    struct UploadResponse: Codable {
        struct File: Codable {
            let kind: String
            let did: String?
            let key: String
            let uploadURL: String
            let method: String
            let requiredHeaders: [String: String]
        }
        let files: [File]
        let expiresAt: String
    }

    struct SignatureSubmission: Codable {
        var signature: String
        var algorithm: String
        var answersHash: String?
    }

    struct DeviceRegistration: Codable {
        var token: String
        var environment: String
    }

    /// What `meta.sealed` holds: the parts of a request only its parties may read.
    public struct SealedMeta: Codable, Equatable {
        public var title: String
        public var note: String
        /// Text the signer agrees to by signing, if any.
        public var consentText: String?

        public init(title: String, note: String = "", consentText: String? = nil) {
            self.title = title
            self.note = note
            self.consentText = consentText
        }
    }

    /// `requests/<id>/keys/<did>.kem`: the document key sealed to one recipient.
    public struct SealedKey: Codable, Equatable {
        /// base64 of the ML-KEM-768 ciphertext.
        public var encapsulation: String
        /// base64 of the document key, ChaChaPoly combined form.
        public var wrapped: String
    }
}

// MARK: - Failures

extension Publish451 {
    public enum Failure: Error, LocalizedError, Equatable {
        /// The server refused, with its reason.
        case server(status: Int, reason: String)
        case malformed(String)
        case badSignature(String)
        /// The decrypted document is not the one the request names. Never sign it.
        case documentMismatch(expected: String, actual: String)
        case notASigner(String)

        public var errorDescription: String? {
            switch self {
            case let .server(status, reason): return "Publish451 refused (\(status)): \(reason)"
            case let .malformed(what): return "Malformed response: \(what)"
            case let .badSignature(what): return what
            case let .documentMismatch(expected, actual):
                return "This document does not match the one you were asked to sign (expected \(expected), got \(actual)). Do not sign it."
            case let .notASigner(did): return "\(did) is not a signer on this request"
            }
        }
    }
}
