//
//  Server451Attestation.swift
//  451Clients
//
//  Attests that a document existed, without handing 451 the document.
//
//  ── What this path is for ──────────────────────────────────────────────────────────────
//
//  A document that is not a 451 document does not get published *into* 451. The client keeps
//  it — an S3 container, Dropbox, Box, anywhere it can be fetched from later — and 451 records
//  an attestation: these bytes hashed to this, under this author, at this point in time.
//
//  So this is the opposite of `Server451DocumentEnvelope`, which posts the bytes themselves to
//  `/api/document/submit` and asks the server to keep them. That route refuses anything whose
//  custody is not "451", and this route refuses custody "451" — they are deliberately disjoint.
//  The server says so in its own response:
//
//      "This server holds no copy of these bytes. Keep them; the attestation is only worth what
//       the file you still have hashes to."
//
//  A consequence worth stating plainly: losing the file destroys the value of the attestation.
//  There is nothing to recover it from. Whatever calls this is responsible for the bytes having
//  a durable home *before* the attestation is worth making.
//
//  ── Why a PDF needs no embedded signature here ─────────────────────────────────────────
//
//  The author signs a canonical string that *contains* the hash; the signature is transmitted
//  alongside, never written back into the file. So the circularity that makes signing an
//  embedded-metadata PDF hard — a signature that has to live inside the bytes it signs — simply
//  does not arise on this path. Nothing is embedded, so nothing moves.
//
//  ── An open gap ───────────────────────────────────────────────────────────────────────
//
//  The attestation record has no field for a retrieval URL. `custody` is "committed" (nobody
//  reachable holds it) or "custodian" (a named did:web does), and the server's own comment says
//  "where the bytes actually are lives in that custodian's own did:web document, not here."
//
//  That does not cover the ordinary case of someone putting their file in their own Dropbox: it
//  is retrievable, so "committed" misdescribes it, but they are not a did:web custodian either.
//  `attestedLocation` below records the URL client-side so it is not simply lost, but it is NOT
//  sent — there is nowhere to put it — and NOT signed. Until the record grows a place for it,
//  a URL is a local note, not part of the attestation.
//

import Foundation
import CryptoKit

public enum Server451Attestation {

    public enum AttestationError: Error, CustomStringConvertible {
        case custodyNotAttestable
        case noMedia
        case signingFailed(String)
        case transport(String)
        case refused(Int, String)

        public var description: String {
            switch self {
            case .custodyNotAttestable:
                return "Custody \"451\" means the server keeps the bytes, which is what "
                    + "/api/document/submit is for. An attestation is for documents 451 does "
                    + "not hold."
            case .noMedia:
                return "An attestation with no media and no capture session records nothing."
            case .signingFailed(let why):
                return "Could not sign the attestation: \(why)"
            case .transport(let why):
                return "Could not reach the attestation endpoint: \(why)"
            case .refused(let code, let body):
                return "The server refused the attestation (HTTP \(code)): \(body)"
            }
        }
    }

    /// Never `s451` — that is the submit path. Mirrors `DocumentCustody` minus the case this
    /// route rejects, so an unattestable custody cannot be constructed here at all.
    public enum Custody: String {
        /// Nobody reachable holds the bytes.
        case committed
        /// A named did:web holds them.
        case custodian
    }

    public enum Audience: String {
        case publicAudience = "public"
        case privateAudience = "private"
        case named
    }

    /// One file in the record.
    ///
    /// A list rather than a single hash because a capture can be a set — the keystone pair is
    /// two photographs that mean one thing. An ordinary document is a list of one.
    public struct MediaItem: Equatable {
        public let hash: String
        /// "document", "photo", "video". Recorded by the server, not interpreted.
        public let kind: String
        public let sequence: Int
        public let mediaType: String?
        public let sizeBytes: Int?

        public init(hash: String, kind: String = "document", sequence: Int = 0,
                    mediaType: String? = nil, sizeBytes: Int? = nil) {
            self.hash = hash
            self.kind = kind
            self.sequence = sequence
            self.mediaType = mediaType
            self.sizeBytes = sizeBytes
        }

        /// Hashes the bytes and describes them. The hash is what the attestation is *about*, so
        /// it is computed here rather than accepted from a caller that might compute it
        /// differently.
        public init(hashing data: Data, kind: String = "document", sequence: Int = 0,
                    mediaType: String? = nil) {
            self.init(hash: Self.sha256Hex(data), kind: kind, sequence: sequence,
                      mediaType: mediaType, sizeBytes: data.count)
        }

        /// sha256 of the bytes, 64 lowercase hex characters — the form the server records.
        public static func sha256Hex(_ data: Data) -> String {
            SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
        }
    }

    public struct Receipt: Codable, Equatable {
        public let success: Bool
        public let documentId: String
        public let media: [String]
        public let custody: String
        public let audience: String
        public let blockchainBlockIndex: Int
        public let blockchainBlockHash: String
        public let note: String
    }

    // MARK: - The signed string

    /// The exact string the author signs, byte for byte as the server rebuilds it in
    /// `DocumentAttestationData.canonicalInput`.
    ///
    /// It covers the hashes *and their order*, the audience, and the title, each for a reason
    /// the server documents: unsigned hashes would let the files be swapped while the record
    /// still verified; an unsigned audience would let a private record be republished as
    /// public by whoever relayed it; an unsigned title on a public record could be rewritten
    /// afterwards into a description of something the files do not show.
    ///
    /// Absent optionals are the literal strings `NONE`, not empty — a detail that silently
    /// produces an unverifiable signature if got wrong, which is why it is pinned by tests.
    public static func canonicalInput(
        authorDID: String,
        custody: Custody,
        audience: Audience,
        title: String?,
        captureSessionId: String?,
        media: [MediaItem]
    ) -> String {
        let items = media
            .sorted { $0.sequence < $1.sequence }
            .map { "\($0.sequence):\($0.kind):\($0.hash)" }
            .joined(separator: ",")
        return "451-ATTEST-V2:\(authorDID):\(custody.rawValue):\(audience.rawValue):"
            + "\(title ?? "NONE"):\(captureSessionId ?? "NONE"):\(items)"
    }

    // MARK: - Attesting

    /// Signs and records an attestation.
    ///
    /// `attestedLocation` is where the caller has put the bytes. It is kept for the caller's
    /// own records and deliberately not transmitted — see the note at the top of this file.
    @discardableResult
    public static func attest(
        media: [MediaItem],
        author: Persona,
        custody: Custody,
        audience: Audience,
        title: String? = nil,
        documentId: String? = nil,
        captureSessionId: String? = nil,
        capturedAt: Date? = nil,
        latitude: Double? = nil,
        longitude: Double? = nil,
        attestedLocation: URL? = nil,
        session: URLSession = .shared
    ) async throws -> Receipt {

        guard !media.isEmpty || captureSessionId != nil else {
            throw AttestationError.noMedia
        }

        let signed = canonicalInput(
            authorDID: author.id,
            custody: custody,
            audience: audience,
            title: title,
            captureSessionId: captureSessionId,
            media: media
        )

        // Signing works here, unlike key agreement: a persona holds a Secure Enclave *signing*
        // key, and this is a signature. See DocumentDecryptionService for the case that does
        // not work.
        let authorSignature: String
        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(signed.utf8), for: author.id)
            authorSignature = Data(signature.derRepresentation).base64EncodedString()
        } catch {
            throw AttestationError.signingFailed(
                "as \(author.id). An attestation unsigned by its author records nothing: \(error)")
        }

        var body: [String: Any] = [
            "media": media.sorted { $0.sequence < $1.sequence }.map { item -> [String: Any] in
                var encoded: [String: Any] = [
                    "hash": item.hash,
                    "kind": item.kind,
                    "sequence": item.sequence,
                ]
                if let mediaType = item.mediaType { encoded["mediaType"] = mediaType }
                if let sizeBytes = item.sizeBytes { encoded["sizeBytes"] = sizeBytes }
                return encoded
            },
            "authorDID": author.id,
            "custody": custody.rawValue,
            "audience": audience.rawValue,
            "authorSignature": authorSignature,
        ]
        if let documentId { body["documentId"] = documentId }
        if let captureSessionId { body["captureSessionId"] = captureSessionId }
        if let capturedAt {
            body["capturedAt"] = ISO8601DateFormatter().string(from: capturedAt)
        }
        // Coarse and optional. A witness record is usually worth more with a place attached and
        // worth less if that place identifies someone's home, so this is passed only when the
        // caller decided to.
        if let latitude { body["latitude"] = latitude }
        if let longitude { body["longitude"] = longitude }
        if let title { body["title"] = title }

        _ = attestedLocation   // held for the caller; see the file note

        guard let base = URL(string: ServerConfig.baseURL) else {
            throw AttestationError.transport("ServerConfig.baseURL is not a URL")
        }
        var request = URLRequest(url: base.appendingPathComponent("api/document/attest"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            throw AttestationError.transport("could not serialise the attestation: \(error)")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AttestationError.transport("\(error)")
        }
        guard let http = response as? HTTPURLResponse else {
            throw AttestationError.transport("no HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            throw AttestationError.refused(
                http.statusCode,
                String(data: data, encoding: .utf8) ?? "<unreadable body>")
        }
        do {
            return try JSONDecoder().decode(Receipt.self, from: data)
        } catch {
            throw AttestationError.transport("could not decode the receipt: \(error)")
        }
    }
}
