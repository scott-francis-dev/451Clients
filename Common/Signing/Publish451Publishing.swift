//
//  Publish451Publishing.swift
//  451Clients
//
//  Signator's side of Publish451's publishing routes (Publish451/Documentation/PUBLISHING.md §3):
//  publish, revoke, access codes and attestations. Replaces S451's `/api/document/submit`
//  (`Server451DocumentEnvelope`), `/api/documents/by-access-code` and `/api/document/attest`
//  (`Server451Attestation`), none of which a current client could complete.
//
//  - A publish is a signing request that ends somewhere permanent. `named`: sealed on this device
//    to the author, the signers and any readers, exactly as a request is. `world`: the plaintext
//    is uploaded, because publishing it means making it public; it becomes public and searchable
//    when complete.
//  - Every signed message is built here byte for byte as the server rebuilds it, and the tests
//    write them out literally.
//

import CryptoKit
import Foundation

extension Publish451 {
    public static let publishKind = "publish"

    public enum Audience: String, Codable, CaseIterable {
        /// Public and searchable once complete.
        case world
        /// Sealed to its roster: the author, the signers and any named readers.
        case named
    }
}

// MARK: - Revocation

extension Publish451 {
    /// The author's signed, final withdrawal of a published document.
    public struct Revocation: Codable, Equatable {
        public var id: String
        public var author: String
        public var manifestHash: String
        /// Public, for a document that was public.
        public var reason: String?
        public var signature: String
        public var algorithm: String
        public var revokedAt: String

        public static let maxReason = 1000
    }

    /// `451-REVOKE-V1`: what the author signs. The reason is committed to by its hash, so any
    /// text signs unambiguously.
    public static func revokeMessage(id: String, manifestHash: String, reason: String?) -> Data {
        Data("""
            451-REVOKE-V1
            document: \(id)
            request: \(manifestHash)
            reason: \(reason.map { "sha256:" + sha256Hex(Data($0.utf8)) } ?? "none")
            """.utf8)
    }

    struct RevocationSubmission: Codable {
        var reason: String?
        var signature: String
        var algorithm: String
    }
}

// MARK: - Access codes

extension Publish451 {
    /// `451-XXXX-XXXX`: 8 characters of Crockford base32. A code finds a document; it never
    /// grants reading one.
    public enum AccessCode {
        static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        static let length = 8

        /// The code's written form, or nil if `s` isn't a code. Forgives what's read off a slip:
        /// case, dashes and spaces, the `451` left off, `O` for `0`, `I` or `L` for `1`. The
        /// server applies the same rule.
        public static func canonical(_ s: String) -> String? {
            var chars: [Character] = []
            for c in s.uppercased() {
                switch c {
                case "-", " ": continue
                case "O": chars.append("0")
                case "I", "L": chars.append("1")
                default:
                    guard alphabet.contains(c) else { return nil }
                    chars.append(c)
                }
            }
            if chars.count == 3 + length, String(chars.prefix(3)) == "451" { chars.removeFirst(3) }
            guard chars.count == length else { return nil }
            return "451-\(String(chars.prefix(4)))-\(String(chars.suffix(4)))"
        }
    }

    struct AccessCodeRequest: Codable { var code: String? }
    struct AccessCodeResponse: Codable { var id: String; var code: String }

    /// What a code finds.
    public struct AccessCodeResolution: Codable, Equatable {
        public let id: String
        /// `request` or `publish`.
        public let kind: String
        public let audience: String?
        /// A revoked publish still resolves, so the holder learns it was taken back.
        public let revoked: Bool
        public let publicURL: String?
    }
}

// MARK: - Attestations

extension Publish451 {
    /// One file in an attestation. `hash` is `sha256:<hex>` of bytes this device holds.
    public struct AttestedItem: Codable, Equatable {
        public var sequence: Int
        /// `document`, `photo`, `video`, ...
        public var kind: String
        public var hash: String
        public var mediaType: String?
        public var size: Int?

        public init(sequence: Int, kind: String, hash: String, mediaType: String? = nil, size: Int? = nil) {
            self.sequence = sequence
            self.kind = kind
            self.hash = hash
            self.mediaType = mediaType
            self.size = size
        }

        /// Hashes the bytes here, rather than trusting a hash computed elsewhere.
        public init(hashing data: Data, sequence: Int = 0, kind: String = "document", mediaType: String? = nil) {
            self.init(sequence: sequence, kind: kind, hash: RequestSealer.documentHash(data), mediaType: mediaType, size: data.count)
        }
    }

    public enum Custody: String, Codable {
        /// Nobody reachable is said to hold the bytes.
        case committed
        /// A named `did:web` holds them.
        case custodian
    }

    public enum AttestationAudience: String, Codable {
        /// Anyone may read the attestation.
        case world
        /// Only its author. The ledger block, which holds only hashes, is public either way.
        case `private`
    }

    /// What the author signs: `"451-ATTEST-V3\n" + canonical(statement)`.
    public struct AttestationStatement: Codable, Equatable {
        public var v: Int
        public var id: String
        public var author: String
        public var custody: String
        public var custodian: String?
        /// An https URL where the author keeps the bytes.
        public var heldAt: String?
        public var audience: String
        public var title: String?
        public var captureSessionId: String?
        public var capturedAt: String?
        /// `"<lat>,<lon>"`, at most 4 decimal places.
        public var place: String?
        public var media: [AttestedItem]
        public var createdAt: String

        public func canonical() throws -> Data { try CanonicalJSON.encode(self) }
        public func message() throws -> Data { Data("451-ATTEST-V3\n".utf8) + (try canonical()) }
        public func hash() throws -> String { sha256Hex(try canonical()) }

        /// `"<lat>,<lon>"` rounded to 4 decimal places (about 11 m), as the server requires.
        public static func place(latitude: Double, longitude: Double) -> String {
            func f(_ d: Double) -> String {
                var s = String(format: "%.4f", d)
                while s.hasSuffix("0") { s.removeLast() }
                if s.hasSuffix(".") { s.removeLast() }
                return s == "-0" ? "0" : s
            }
            return "\(f(latitude)),\(f(longitude))"
        }
    }

    public struct SignedAttestation: Codable, Equatable {
        public var statement: AttestationStatement
        public var signature: String
        public var algorithm: String
    }

    public struct AttestationRecord: Codable, Equatable {
        public var attestation: SignedAttestation
        public var attestedAt: String
    }

    public struct AttestationView: Codable, Equatable {
        public let record: AttestationRecord
        public let ledger: LedgerRef
    }
}

// MARK: - The client

extension Publish451Client {
    /// Publishes a document (PUBLISHING.md §3). With no signers it is complete at once: a `world`
    /// one is then public and searchable. `meta` is a `named` document's sealed title and note;
    /// a `world` document's are its open `metadata` (`title`, `description`).
    public func publish(document: Data, contentType: String, audience: Publish451.Audience,
                        signers: [Publish451.SignerEntry] = [], readers: [String]? = nil,
                        meta: Publish451.SealedMeta? = nil, metadata: [String: String]? = nil, concepts: [String]? = nil,
                        lifetime: TimeInterval = Publish451.maxLifetime,
                        id: String = Publish451.newRequestId()) async throws -> Publish451.RequestRecord {
        let documentHash: String
        let uploads: [(Publish451.UploadFile, Data)]
        switch audience {
        case .world:
            documentHash = Publish451.RequestSealer.documentHash(document)
            uploads = [(.init(kind: "plain", did: nil, size: document.count), document)]
        case .named:
            var recipients: [String: MLKEM768.PublicKey] = [did: try sealingKey().sealingPublicKey]
            for p in signers.map(\.did) + (readers ?? []) { recipients[p] = try await persona(p).sealingPublicKey() }
            let sealed = try Publish451.RequestSealer.seal(document, meta: meta ?? .init(title: ""), to: recipients)
            documentHash = sealed.documentHash
            uploads = [(.init(kind: "content", did: nil, size: sealed.content.count), sealed.content),
                       (.init(kind: "meta", did: nil, size: sealed.meta.count), sealed.meta)]
                + sealed.keys.keys.sorted().map { (.init(kind: "key", did: $0, size: sealed.keys[$0]!.count), sealed.keys[$0]!) }
        }
        try await uploadAll(uploads, id: id, route: "/api/publish/uploads")

        let created = now()
        let manifest = Publish451.Manifest.publish(
            id: id, author: did, documentHash: documentHash, contentType: contentType, size: document.count,
            audience: audience, signers: signers, readers: audience == .named ? readers : nil,
            metadata: audience == .world ? metadata : nil, concepts: audience == .world ? concepts : nil,
            createdAt: Publish451.iso(created),
            expiresAt: Publish451.iso(created.addingTimeInterval(min(lifetime, Publish451.maxLifetime))))
        let signature = try signingKey().signatureBytes(for: manifest.requestMessage())
        return try await send("POST", "/api/publish/documents",
                              body: Publish451.SignedManifest(manifest: manifest, signature: signature.base64EncodedString(),
                                                              algorithm: Publish451.signatureAlgorithm))
    }

    /// A published document as its roster sees it, with its public URL and access code.
    public func document(_ id: String) async throws -> Publish451.RequestView {
        try await send("GET", "/api/publish/documents/\(id)")
    }

    /// Revokes a published document this persona authored. Final, and on the ledger; a public one
    /// leaves search and every public bucket. A 503 means it is recorded but not yet finished
    /// everywhere: calling this again finishes it.
    @discardableResult
    public func revoke(_ record: Publish451.RequestRecord, reason: String? = nil) async throws -> Publish451.RequestRecord {
        let id = record.manifest.id
        let message = Publish451.revokeMessage(id: id, manifestHash: record.manifestHash, reason: reason)
        let body = Publish451.RevocationSubmission(reason: reason,
                                                   signature: try signingKey().signatureBytes(for: message).base64EncodedString(),
                                                   algorithm: Publish451.signatureAlgorithm)
        return try await send("POST", "/api/publish/documents/\(id)/revoke", body: body)
    }

    /// The document's access code: the one it has, or a new one. `code`: one this device already
    /// showed (on a printed slip, say). Only the author can give a document its code.
    public func accessCode(for record: Publish451.RequestRecord, code: String? = nil) async throws -> String {
        let id = record.manifest.id
        let path = record.manifest.isPublish ? "/api/publish/documents/\(id)/code" : "/api/signing/requests/\(id)/code"
        let r: Publish451.AccessCodeResponse = try await send("POST", path, body: Publish451.AccessCodeRequest(code: code))
        return r.code
    }

    /// Which document a code finds; nil if none does. Needs no session. Finding isn't reading:
    /// open the document the usual way, which checks the roster.
    public func resolve(code: String) async throws -> Publish451.AccessCodeResolution? {
        guard let c = Publish451.AccessCode.canonical(code) else { return nil }
        do {
            return try await send("GET", "/api/codes/\(c)", auth: .none)
        } catch Publish451.Failure.server(status: 404, _) {
            return nil
        }
    }

    /// Attests that bytes this device holds existed, without giving them to 451. Keep the bytes:
    /// the attestation is worth only what the file still hashes to.
    public func attest(media: [Publish451.AttestedItem], custody: Publish451.Custody = .committed, custodian: String? = nil,
                       heldAt: URL? = nil, audience: Publish451.AttestationAudience = .private, title: String? = nil,
                       captureSessionId: String? = nil, capturedAt: Date? = nil, place: String? = nil,
                       id: String = Publish451.newRequestId()) async throws -> Publish451.AttestationView {
        let statement = Publish451.AttestationStatement(
            v: 1, id: id, author: did, custody: custody.rawValue, custodian: custodian, heldAt: heldAt?.absoluteString,
            audience: audience.rawValue, title: title, captureSessionId: captureSessionId,
            capturedAt: capturedAt.map(Publish451.iso), place: place, media: media, createdAt: Publish451.iso(now()))
        let signed = Publish451.SignedAttestation(statement: statement,
                                                  signature: try signingKey().signatureBytes(for: statement.message()).base64EncodedString(),
                                                  algorithm: Publish451.signatureAlgorithm)
        let view: Publish451.AttestationView = try await send("POST", "/api/publish/attestations", body: signed)
        guard view.record.attestation == signed else { throw Publish451.Failure.malformed("the server recorded a different attestation") }
        return view
    }

    /// An attestation: a `world` one, anyone's; a `private` one, this persona's own. The author's
    /// signature is checked here.
    public func attestation(_ id: String) async throws -> Publish451.AttestationView {
        let view: Publish451.AttestationView = try await send("GET", "/api/publish/attestations/\(id)")
        let a = view.record.attestation
        guard a.statement.id == id else { throw Publish451.Failure.malformed("asked for \(id), got \(a.statement.id)") }
        let author = try await persona(a.statement.author)
        guard a.algorithm == Publish451.signatureAlgorithm, let sig = Data(base64Encoded: a.signature),
              try author.signingPublicKey().isValidSignature(sig, for: a.statement.message()) else {
            throw Publish451.Failure.badSignature("the attestation is not signed by its author, \(a.statement.author)")
        }
        return view
    }

    /// Presigned, create-only uploads, all at once.
    func uploadAll(_ files: [(Publish451.UploadFile, Data)], id: String, route: String) async throws {
        let plan: Publish451.UploadResponse = try await send("POST", route, body: Publish451.UploadRequest(id: id, files: files.map(\.0)))
        try await withThrowingTaskGroup(of: Void.self) { g in
            for f in plan.files {
                guard let data = files.first(where: { $0.0.kind == f.kind && $0.0.did == f.did })?.1 else {
                    throw Publish451.Failure.malformed("an upload for a file that wasn't asked for")
                }
                g.addTask { try await self.upload(data, to: f) }
            }
            try await g.waitForAll()
        }
    }
}
