// VerifiableCredential.swift
// W3C Verifiable Credential data model for institution-issued role credentials.
// https://www.w3.org/TR/vc-data-model/

import Foundation
import CryptoKit

// MARK: - Verifiable Credential

struct VerifiableCredential: Codable, Identifiable, Equatable {

    // W3C standard fields
    var context: [String]       // "@context" in JSON
    var id: String              // "id" in JSON — unique URI for this credential (satisfies Identifiable)
    var type: [String]          // e.g. ["VerifiableCredential", "InstitutionRoleCredential"]
    var issuer: String          // issuer DID (e.g. "did:web:hillsborohospital.org")
    var issuanceDate: String    // ISO 8601
    var expirationDate: String? // ISO 8601, optional
    var credentialSubject: CredentialSubject
    var proof: CredentialProof? // nil until signed

    enum CodingKeys: String, CodingKey {
        case context = "@context"
        case id
        case type
        case issuer
        case issuanceDate
        case expirationDate
        case credentialSubject
        case proof
    }

    init(
        context: [String] = [
            "https://www.w3.org/2018/credentials/v1",
            "https://451.info/credentials/v1"
        ],
        id: String,
        type: [String] = ["VerifiableCredential", "InstitutionRoleCredential"],
        issuer: String,
        issuanceDate: String,
        expirationDate: String? = nil,
        credentialSubject: CredentialSubject,
        proof: CredentialProof? = nil
    ) {
        self.context = context
        self.id = id
        self.type = type
        self.issuer = issuer
        self.issuanceDate = issuanceDate
        self.expirationDate = expirationDate
        self.credentialSubject = credentialSubject
        self.proof = proof
    }

    // MARK: - Subject

    struct CredentialSubject: Codable, Equatable {
        var id: String              // subject DID
        var role: String            // e.g. "Physician", "Nurse", "Admin"
        var department: String?     // e.g. "Internal Medicine"
        var accessLevel: String     // e.g. "provider", "admin", "viewer"
        var institution: String     // e.g. "Hillsboro Hospital"
        var institutionDomain: String // e.g. "hillsborohospital.org"
        var npi: String?            // National Provider Identifier (optional)
        var handle: String?         // e.g. "dr.john.smith.hillsborohospital.org"
    }

    // MARK: - Proof

    struct CredentialProof: Codable, Equatable {
        var type: String                // "JsonWebSignature2020"
        var created: String             // ISO 8601
        var verificationMethod: String  // e.g. "did:web:hillsborohospital.org#key-1"
        var proofPurpose: String        // "assertionMethod"
        var algorithm: String           // SignatureAlgorithm raw value, e.g. "ML-DSA-65"
        var jws: String                 // ML-DSA-65 sig over unsigned credential JSON, base64url
    }
}

// MARK: - Helpers

extension VerifiableCredential {

    /// "did:web:hillsborohospital.org" → "hillsborohospital.org"
    var issuerDomain: String? {
        guard issuer.hasPrefix("did:web:") else { return nil }
        return String(issuer.dropFirst("did:web:".count))
    }

    var isExpired: Bool {
        guard let expStr = expirationDate,
              let expDate = ISO8601DateFormatter().date(from: expStr) else { return false }
        return expDate < Date()
    }

    var isSigned: Bool { proof != nil }

    /// Returns the canonical JSON bytes to sign (credential without the proof field).
    func unsignedJSON() throws -> Data {
        var copy = self
        copy.proof = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(copy)
    }
}

// MARK: - VC Factory

extension VerifiableCredential {

    /// Builds an unsigned InstitutionRoleCredential.
    static func make(
        issuerDID: String,
        subjectDID: String,
        subjectHandle: String?,
        role: String,
        department: String?,
        accessLevel: String,
        institution: String,
        institutionDomain: String,
        npi: String?,
        validForYears: Int = 1
    ) -> VerifiableCredential {
        let now = ISO8601DateFormatter().string(from: Date())
        let expiry = ISO8601DateFormatter().string(
            from: Calendar.current.date(byAdding: .year, value: validForYears, to: Date()) ?? Date()
        )
        let uid = UUID().uuidString.lowercased()
        let credID = "https://\(institutionDomain)/credentials/\(uid)"

        return VerifiableCredential(
            id: credID,
            issuer: issuerDID,
            issuanceDate: now,
            expirationDate: expiry,
            credentialSubject: CredentialSubject(
                id: subjectDID,
                role: role,
                department: department,
                accessLevel: accessLevel,
                institution: institution,
                institutionDomain: institutionDomain,
                npi: npi,
                handle: subjectHandle
            )
        )
    }

    /// Signs the credential using the issuer's ML-DSA-65 key.
    ///
    /// `proof.jws` is the ML-DSA-65 signature over the unsigned credential JSON,
    /// base64url-encoded — 3,309 bytes, not the 64 an ES256 proof carried. The
    /// signature is over the payload bytes directly: ML-DSA hashes internally,
    /// so there is no separate digest step for a verifier to reproduce.
    func signed(
        using signingKey: any SigningKey,
        verificationMethod: String
    ) throws -> VerifiableCredential {
        let payload = try unsignedJSON()
        let jwsB64 = try signingKey.signatureBytes(for: payload).base64URLEncoded

        var result = self
        result.proof = CredentialProof(
            type: "JsonWebSignature2020",
            created: ISO8601DateFormatter().string(from: Date()),
            verificationMethod: verificationMethod,
            proofPurpose: "assertionMethod",
            algorithm: signingKey.algorithm.rawValue,
            jws: jwsB64
        )
        return result
    }

    /// Verifies the proof signature against the issuer's ML-DSA-65 public key.
    ///
    /// The declared algorithm is checked rather than inferred: a proof naming
    /// anything else is rejected outright instead of being fed to an ML-DSA
    /// verifier that would merely return false for the wrong reason.
    func verifySignature(using publicKey: MLDSA65.PublicKey) -> Bool {
        guard let proof = proof,
              proof.algorithm == SignatureAlgorithm.mldsa65.rawValue,
              let sigData = Data(base64URLEncoded: proof.jws),
              let payload = try? unsignedJSON() else { return false }
        return publicKey.isValidSignature(sigData, for: payload)
    }
}

// MARK: - Base64URL (private)

private extension Data {
    var base64URLEncoded: String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded string: String) {
        var b64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        self.init(base64Encoded: b64)
    }
}

// MARK: - Institution Access Request

/// A request from a staff member's Signator for institutional role access.
/// Sent to S451; polled by the institution admin in InstitutionAdminView.
struct InstitutionAccessRequest: Codable, Identifiable, Equatable {
    let id: String              // server-assigned UUID
    let subjectDID: String
    let subjectName: String
    let subjectHandle: String
    let subjectPublicKeyBase64: String
    let npi: String?
    let requestedRole: String
    let institutionDomain: String
    let message: String?        // optional personal note
    let createdAt: String
    var status: String          // "pending" | "approved" | "rejected"
}
