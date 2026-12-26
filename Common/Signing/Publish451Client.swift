//
//  Publish451Client.swift
//  451Clients
//
//  Signator's side of Publish451's signing routes (SIGNING.md §3, §9), for one persona.
//
//  - Authentication: one `451-AUTH-V1` signed request buys a 12-hour session token, so a persona
//    whose signing key is presence-gated pays one Face ID a session, not one per read.
//  - Every content signature (the manifest, a signature, a decline) is its own ML-DSA signature,
//    and so its own Face ID: that is the act that commits the persona.
//  - Nothing here trusts the server for what it can check itself: persona records are verified
//    against their own keys before a document is sealed to them, the author's signature is
//    verified before a document is shown, and a document whose hash isn't the manifest's is
//    refused before Sign is offered.
//

import CryptoKit
import Foundation

public actor Publish451Client {
    public let baseURL: URL
    public let did: String
    let signingKey: () throws -> any SigningKey
    let sealingKey: () throws -> any SealingKey
    private let session: URLSession
    let now: () -> Date
    private var token: (value: String, expires: Date)?

    /// `signingKey` and `sealingKey` are asked for when needed, not held: on a device the signing
    /// key's use prompts for presence. In the app, pass
    /// `{ try SecureEnclaveKeyStore.loadSigningKey(for: did) }` and its sealing counterpart.
    public init(baseURL: URL, did: String,
                signingKey: @escaping () throws -> any SigningKey,
                sealingKey: @escaping () throws -> any SealingKey,
                session: URLSession = .shared, now: @escaping () -> Date = Date.init) {
        self.baseURL = baseURL
        self.did = did
        self.signingKey = signingKey
        self.sealingKey = sealingKey
        self.session = session
        self.now = now
    }

    /// The app's client for a persona whose keys are on this device.
    public static func forPersona(_ did: String, baseURL: URL = Publish451Endpoint.current) -> Publish451Client {
        Publish451Client(baseURL: baseURL, did: did,
                         signingKey: { try SecureEnclaveKeyStore.loadSigningKey(for: did) },
                         sealingKey: { try SecureEnclaveKeyStore.loadSealingKey(for: did) })
    }

    // MARK: - Identity

    /// Registers this persona's public record (`POST /api/personas`). Registering the identical
    /// record again is a no-op; a different record for the same DID is refused.
    @discardableResult
    public func register(displayName: String) async throws -> Publish451.PersonaRecord {
        let key = try signingKey()
        let record = Publish451.PersonaRecord(did: did, displayName: displayName, signingKey: key.signingPublicKey,
                                              sealingKey: try sealingKey().sealingPublicKey, createdAt: now())
        let signed = Publish451.SignedPersona(record: record,
                                              signature: try key.signatureBytes(for: record.signedMessage()).base64EncodedString(),
                                              algorithm: Publish451.signatureAlgorithm)
        let view: Publish451.PersonaView = try await send("POST", "/api/personas", body: signed, auth: .none)
        return view.record
    }

    /// A persona's public record, with its self-signature checked here.
    public func persona(_ did: String) async throws -> Publish451.PersonaRecord {
        let view: Publish451.PersonaView = try await send("GET", "/api/personas/\(did)", auth: .none)
        let record = try view.verified()
        guard record.did == did else { throw Publish451.Failure.malformed("asked for \(did), got \(record.did)") }
        return record
    }

    // MARK: - Signer

    /// `to-sign`: waiting for this persona. `signed`: done. `sent`: this persona's own requests.
    public func inbox(_ box: Publish451.Box = .toSign, limit: Int = 50) async throws -> [Publish451.Summary] {
        let r: Publish451.InboxResponse = try await send("GET", "/api/signing/inbox?box=\(box.rawValue)&limit=\(limit)")
        return r.requests
    }

    public func request(_ id: String) async throws -> Publish451.RequestView {
        try await send("GET", "/api/signing/requests/\(id)")
    }

    /// Fetches, verifies and decrypts a request or a publish (SIGNING.md §3.6). Throws
    /// `documentMismatch` rather than return a document that isn't the one named. A `world`
    /// publish isn't sealed: its title and description are its open metadata.
    public func open(_ id: String) async throws -> Publish451.OpenedRequest {
        let view = try await request(id)
        let record = view.record
        guard record.manifest.id == id else { throw Publish451.Failure.malformed("asked for \(id), got \(record.manifest.id)") }
        try await verifyAuthor(record)
        if record.manifest.isWorld {
            let document = try await download(view.files.content)
            let actual = Publish451.RequestSealer.documentHash(document)
            guard actual == record.manifest.documentHash else {
                throw Publish451.Failure.documentMismatch(expected: record.manifest.documentHash, actual: actual)
            }
            let md = record.manifest.metadata ?? [:]
            return Publish451.OpenedRequest(record: record, document: document,
                                            meta: .init(title: md["title"] ?? "", note: md["description"] ?? ""))
        }
        guard let metaLink = view.files.meta, let keyLink = view.files.key else {
            throw Publish451.Failure.malformed("\(id) is sealed, and its meta or key link is missing")
        }
        async let content = download(view.files.content)
        async let meta = download(metaLink)
        async let key = download(keyLink)
        return try Publish451.RequestSealer.open(record, content: try await content, meta: try await meta,
                                                key: try await key, as: did, using: try sealingKey())
    }

    /// Signs an opened request. `answers` are the signer's consent answers, if the request asks for
    /// any: only their hash reaches the server, inside the signature.
    @discardableResult
    public func sign(_ opened: Publish451.OpenedRequest, answers: [String: String]? = nil) async throws -> Publish451.RequestRecord {
        let r = opened.record
        guard let role = r.manifest.role(of: did) else { throw Publish451.Failure.notASigner(did) }
        let answersHash = try answers.map(Publish451.answersHash)
        let message = Publish451.signMessage(manifestHash: r.manifestHash, documentHash: r.manifest.documentHash,
                                             signer: did, role: role, answersHash: answersHash)
        let body = Publish451.SignatureSubmission(signature: try signingKey().signatureBytes(for: message).base64EncodedString(),
                                                  algorithm: Publish451.signatureAlgorithm, answersHash: answersHash)
        return try await send("POST", "/api/signing/requests/\(r.manifest.id)/signatures", body: body)
    }

    /// Declines. Final: the request can't complete, and the author is told. No reason is sent.
    @discardableResult
    public func decline(_ record: Publish451.RequestRecord) async throws -> Publish451.RequestRecord {
        guard let role = record.manifest.role(of: did) else { throw Publish451.Failure.notASigner(did) }
        let message = Publish451.declineMessage(manifestHash: record.manifestHash, signer: did, role: role)
        let body = Publish451.SignatureSubmission(signature: try signingKey().signatureBytes(for: message).base64EncodedString(),
                                                  algorithm: Publish451.signatureAlgorithm, answersHash: nil)
        return try await send("POST", "/api/signing/requests/\(record.manifest.id)/decline", body: body)
    }

    // MARK: - Author

    /// Seals, uploads and submits a request for signature (SIGNING.md §3.1–§3.3). Returns the
    /// server's record; the caller then emails each signer the link.
    public func submit(document: Data, contentType: String, meta: Publish451.SealedMeta,
                       signers: [Publish451.SignerEntry], lifetime: TimeInterval = Publish451.maxLifetime,
                       id: String = Publish451.newRequestId()) async throws -> Publish451.RequestRecord {
        // Seal to keys checked against each persona's own signature, never to a bare server answer.
        var recipients: [String: MLKEM768.PublicKey] = [did: try sealingKey().sealingPublicKey]
        for s in signers { recipients[s.did] = try await persona(s.did).sealingPublicKey() }
        let sealed = try Publish451.RequestSealer.seal(document, meta: meta, to: recipients)

        var files = [Publish451.UploadFile(kind: "content", did: nil, size: sealed.content.count),
                     Publish451.UploadFile(kind: "meta", did: nil, size: sealed.meta.count)]
        files += sealed.keys.keys.sorted().map { Publish451.UploadFile(kind: "key", did: $0, size: sealed.keys[$0]!.count) }
        let plan: Publish451.UploadResponse = try await send("POST", "/api/signing/uploads",
                                                             body: Publish451.UploadRequest(id: id, files: files))
        try await withThrowingTaskGroup(of: Void.self) { g in
            for f in plan.files {
                let data: Data
                switch f.kind {
                case "content": data = sealed.content
                case "meta": data = sealed.meta
                default:
                    guard let d = f.did, let k = sealed.keys[d] else { throw Publish451.Failure.malformed("an upload for an unknown key") }
                    data = k
                }
                g.addTask { try await self.upload(data, to: f) }
            }
            try await g.waitForAll()
        }

        let created = now()
        let manifest = Publish451.Manifest(id: id, author: did, documentHash: sealed.documentHash, contentType: contentType,
                                           size: sealed.size, signers: signers, createdAt: Publish451.iso(created),
                                           expiresAt: Publish451.iso(created.addingTimeInterval(min(lifetime, Publish451.maxLifetime))))
        let signature = try signingKey().signatureBytes(for: manifest.requestMessage())
        return try await send("POST", "/api/signing/requests",
                              body: Publish451.SignedManifest(manifest: manifest, signature: signature.base64EncodedString(),
                                                              algorithm: Publish451.signatureAlgorithm))
    }

    // MARK: - Push

    /// Registers this device's APNs token. `environment` is the app's `aps-environment`.
    public func registerDevice(token: Data, environment: String) async throws {
        let hex = token.map { String(format: "%02x", $0) }.joined()
        let _: Ignored = try await send("POST", "/api/devices",
                                        body: Publish451.DeviceRegistration(token: hex, environment: environment))
    }

    // MARK: - Checks

    /// The author's signature over the manifest, against the author's published key.
    func verifyAuthor(_ r: Publish451.RequestRecord) async throws {
        let author = try await persona(r.manifest.author)
        guard r.algorithm == Publish451.signatureAlgorithm,
              let sig = Data(base64Encoded: r.authorSignature),
              try author.signingPublicKey().isValidSignature(sig, for: r.manifest.requestMessage()) else {
            throw Publish451.Failure.badSignature("the request is not signed by its author, \(r.manifest.author)")
        }
        guard try r.manifest.hash() == r.manifestHash else {
            throw Publish451.Failure.badSignature("the request's manifest hash does not match its manifest")
        }
    }

    // MARK: - HTTP

    enum Auth { case none, session, signed }
    struct Ignored: Decodable {}
    struct VaporError: Decodable { let reason: String }

    /// A session token, from cache or from one signed request.
    func sessionToken() async throws -> String {
        if let t = token, t.expires.timeIntervalSince(now()) > 300 { return t.value }
        let r: Publish451.SessionResponse = try await send("POST", "/api/auth/session", auth: .signed)
        token = (r.token, Publish451.parseISO(r.expiresAt) ?? now().addingTimeInterval(3600))
        return r.token
    }

    func send<T: Decodable>(_ method: String, _ pathAndQuery: String, auth: Auth = .session) async throws -> T {
        try await send(method, pathAndQuery, bodyData: nil, auth: auth)
    }

    func send<T: Decodable, B: Encodable>(_ method: String, _ pathAndQuery: String, body: B, auth: Auth = .session) async throws -> T {
        try await send(method, pathAndQuery, bodyData: try JSONEncoder().encode(body), auth: auth)
    }

    private func send<T: Decodable>(_ method: String, _ pathAndQuery: String, bodyData: Data?, auth: Auth,
                                    retried: Bool = false) async throws -> T {
        guard let url = URL(string: pathAndQuery, relativeTo: baseURL) else { throw Publish451.Failure.malformed("bad path \(pathAndQuery)") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bodyData {
            req.httpBody = bodyData
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        switch auth {
        case .none: break
        case .session: req.setValue("Bearer \(try await sessionToken())", forHTTPHeaderField: "Authorization")
        case .signed:
            let stamp = Publish451.iso(now())
            let message = Publish451.authMessage(method: method, pathAndQuery: pathAndQuery, timestamp: stamp, body: bodyData ?? Data())
            req.setValue(did, forHTTPHeaderField: "X-451-DID")
            req.setValue(stamp, forHTTPHeaderField: "X-451-Timestamp")
            req.setValue(try signingKey().signatureBytes(for: message).base64EncodedString(), forHTTPHeaderField: "X-451-Signature")
        }
        let (data, response) = try await session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            // An expired or rotated session: get a new one, once.
            if status == 401, auth == .session, !retried {
                token = nil
                return try await send(method, pathAndQuery, bodyData: bodyData, auth: auth, retried: true)
            }
            let reason = (try? JSONDecoder().decode(VaporError.self, from: data))?.reason
                ?? String(data: data, encoding: .utf8) ?? ""
            throw Publish451.Failure.server(status: status, reason: reason)
        }
        if T.self == Ignored.self { return Ignored() as! T }
        do { return try JSONDecoder().decode(T.self, from: data) } catch {
            throw Publish451.Failure.malformed("\(method) \(pathAndQuery): \(error)")
        }
    }

    /// A presigned GET of a sealed file. Ciphertext, so no auth beyond the link.
    func download(_ link: String) async throws -> Data {
        guard let url = URL(string: link) else { throw Publish451.Failure.malformed("bad file link") }
        let (data, response) = try await session.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Publish451.Failure.server(status: status, reason: "fetching a sealed file") }
        return data
    }

    /// A presigned, create-only PUT, sending exactly the headers the URL was signed with.
    nonisolated func upload(_ data: Data, to f: Publish451.UploadResponse.File) async throws {
        guard let url = URL(string: f.uploadURL) else { throw Publish451.Failure.malformed("bad upload link") }
        var req = URLRequest(url: url)
        req.httpMethod = f.method
        for (k, v) in f.requiredHeaders { req.setValue(v, forHTTPHeaderField: k) }
        let (_, response) = try await session.upload(for: req, from: data)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Publish451.Failure.server(status: status, reason: status == 412
                ? "\(f.kind) was already uploaded for this request; a request's files can't change"
                : "uploading \(f.kind)")
        }
    }
}

/// Where Publish451 is. Set by the user in settings, under `publish451URL`.
public enum Publish451Endpoint {
    public static let defaultsKey = "publish451URL"
    /// Not yet deployed anywhere public; a local server during development.
    public static let fallback = URL(string: "http://localhost:8890")!

    public static var current: URL {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(URL.init(string:)) ?? fallback
    }
}
