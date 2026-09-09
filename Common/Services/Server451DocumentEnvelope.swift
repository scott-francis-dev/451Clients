//
//  Server451DocumentEnvelope.swift
//  451Clients
//
//  Builds the JSON body that `POST /api/document/submit` can actually parse.
//
//  Why this exists, rather than sending the document as text with metadata alongside:
//
//  The endpoint reads the *entire request body* as the document bytes. There is no multipart
//  parsing — a metadata part is never looked at. And the server's `MetadataExtractor` has no
//  text branch at all: `determineFileType` sniffs bytes only (leading `{` → json, `%PDF-` → pdf,
//  image magic → image, everything else → `.unknown`), and `.unknown` throws "Unsupported file
//  type". A `.txt` body carrying an embedded metadata comment is unreadable either way.
//
//  So for the flows whose whole purpose is to *declare* things — who may sign, which parties are
//  named, whether a code should be minted — JSON is the only format that reaches the logic.
//
//  The shape below is not a guess. It matches, key for key, what the server reads:
//
//    MetadataExtractor.extractJsonMetadata      reads `document["metadata"]`
//    MetadataExtractor.extractAndReturnMetadata  requires documentId, version, authorDIDs,
//                                                documentPublicKey, personaPublicKeys
//    DocumentController.resolveDeclaredAccessRights   requires `accessrights`, no default
//    DocumentController.partyList                reads `participants` / `verifiers`
//    DocumentController (open-signing gate)      reads `signingPolicy == "open"`, `accessCode`
//
//  One bonus of being JSON: the server signs it with the *canonical* digest
//  (`canonicalSubmitterDigest` — sorted keys, submitterSignature blanked) rather than a hash of
//  the exact bytes, so the digest does not move with incidental serialisation differences.
//

import Foundation
import CryptoKit

public enum Server451DocumentEnvelope {

    public enum EnvelopeError: Error {
        case encodingFailed(String)
        case signingFailed(String)
    }

    /// The server accepts exactly these two, and supplies no default — a document that
    /// declares neither is refused before anything else is looked at.
    public enum AccessRights: String {
        case publicRights = "public"
        case privateRights = "private"
    }

    /// Wraps `content` and `metadata` in the envelope the submit endpoint parses.
    ///
    /// - Parameters:
    ///   - content: The document body. Carried as a string field, not as the raw request body.
    ///   - metadata: The typed metadata this flow already builds. Its `customFields` are hoisted
    ///     to the top of the metadata block (see below).
    ///   - author: The publishing persona. Supplies the DID and public key the server requires.
    ///   - accessRights: Must be declared. `.privateRights` is right for anything read only by
    ///     the people who sign it — a consent form, a two-party contract.
    ///   - signingPolicy: Pass `"open"` to have the server mint an access code and accept
    ///     signatures from anyone holding it. Absent means a roster document.
    ///   - requestedAccessCode: A specific code to request, when the flow already showed one.
    ///   - participants / verifiers: Named parties. Each becomes a **required signature**.
    ///   - witnesses: Named parties who should receive the document but owe nothing. The server
    ///     deliberately does not add these as pending signers, which is what makes them the right
    ///     list for people a document is *about* rather than people it waits on.
    public static func make(
        content: String,
        metadata: DocumentMetadata451,
        author: Persona,
        accessRights: AccessRights,
        signingPolicy: String? = nil,
        requestedAccessCode: String? = nil,
        participants: [String] = [],
        verifiers: [String] = [],
        witnesses: [String] = []
    ) throws -> Data {

        var block = try metadataBlock(
            metadata: metadata,
            author: author,
            accessRights: accessRights,
            signingPolicy: signingPolicy,
            requestedAccessCode: requestedAccessCode,
            participants: participants,
            verifiers: verifiers,
            witnesses: witnesses
        )

        // ---- The submitter signature ------------------------------------------------------
        //
        // Not optional. A document with no `metadata.submitterSignature` is refused outright:
        //
        //   403 "Missing metadata.submitterSignature; the document must be signed by its
        //        claimed author … so authorship is accountable."
        //
        // It is also what makes the author's own row land as `verified` rather than leaving
        // them permanently owing a signature on their own document.
        //
        // The digest is computed exactly as the server recomputes it in
        // `canonicalSubmitterDigest`: blank the signature field, serialise the *whole
        // envelope* with sorted keys, unescape the forward slashes JSONSerialization adds,
        // and SHA-256 the result. The signature is then over a fixed message that binds the
        // author and the declared access rights to that digest — which is why accessrights
        // cannot be quietly changed after the fact.
        //
        // Blanking works here because the envelope is re-serialised after signing, so the
        // field's width is free to change. A PDF cannot do that — its xref table stores byte
        // offsets — which is why `Server451PDFEnvelope` reserves a fixed-width hole instead.
        block["submitterSignature"] = ""

        let unsigned: [String: Any] = ["metadata": block, "content": content]
        let digest = try canonicalDigest(of: unsigned)

        let message = "451-SUBMIT:\(author.id):\(accessRights.rawValue):\(digest)"
        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(message.utf8), for: author.id)
            block["submitterSignature"] = Data(signature.derRepresentation).base64EncodedString()
        } catch {
            throw EnvelopeError.signingFailed(
                "Could not sign as \(author.id). A document must be signed by its author: \(error)")
        }

        let envelope: [String: Any] = ["metadata": block, "content": content]
        do {
            // Sorted keys so the same document serialises the same way twice, and so the
            // bytes the server re-derives the digest from are the bytes we signed over.
            return try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])
        } catch {
            throw EnvelopeError.encodingFailed("Could not serialise envelope: \(error)")
        }
    }

    /// The metadata block both envelopes publish, minus `submitterSignature`.
    ///
    /// Shared because the required-key contract is the expensive knowledge here — five keys
    /// whose absence is reported as a missing sixth — and a second copy of it would drift.
    /// The signature is deliberately *not* set: JSON blanks the field and re-serialises,
    /// while a PDF must reserve a fixed-width hole it can overwrite in place. See
    /// `Server451PDFEnvelope`.
    static func metadataBlock(
        metadata: DocumentMetadata451,
        author: Persona,
        accessRights: AccessRights,
        signingPolicy: String? = nil,
        requestedAccessCode: String? = nil,
        participants: [String] = [],
        verifiers: [String] = [],
        witnesses: [String] = []
    ) throws -> [String: Any] {

        // Start from the typed metadata's own encoded form so nothing a flow already sets is lost.
        var block: [String: Any]
        do {
            let encoded = try JSONEncoder().encode(metadata)
            block = (try JSONSerialization.jsonObject(with: encoded) as? [String: Any]) ?? [:]
        } catch {
            throw EnvelopeError.encodingFailed("Could not encode DocumentMetadata451: \(error)")
        }

        // `customFields` is a nested dictionary, and the server's `flattenMetadata` explodes
        // nested dictionaries into dotted keys *and deletes the parent* — so "requestType" would
        // arrive as "customFields.requestType" and nothing would ever find it.
        //
        // Hoisting them is also what every client read site already expects: MainTabView reads
        // metadata["requestType"], metadata["verifierDID"], metadata["milestones"] flat.
        if let custom = metadata.customFields {
            block.removeValue(forKey: "customFields")
            for (key, value) in custom where block[key] == nil {
                block[key] = value
            }
        }

        // The five keys the extractor validates before it will return anything at all.
        block["documentId"] = metadata.id ?? UUID().uuidString
        block["version"] = "1.0"
        block["authorDIDs"] = [author.id]
        // An array, matching the shape the server's own consent-flow test publishes. The
        // extractor converts an NSArray here and merely null-checks anything else.
        block["documentPublicKey"] = [author.publicKeyBase64]

        // An array, deliberately, and this one is worth stating plainly: a *dictionary* here gets
        // flattened into "personaPublicKeys.<did>" with the parent key removed, which then fails
        // the required-key check. The failure is then reported as a missing `accessrights`,
        // because DocumentController swallows extraction errors with `try?` and dies at the next
        // gate. That misreported error is why this contract was hard to find.
        block["personaPublicKeys"] = [author.publicKeyBase64]

        // Required, and there is no default.
        block["accessrights"] = accessRights.rawValue

        if let signingPolicy, !signingPolicy.isEmpty {
            block["signingPolicy"] = signingPolicy
        }
        if let requestedAccessCode, !requestedAccessCode.isEmpty {
            block["accessCode"] = requestedAccessCode
        }
        // Party lists are accepted as real JSON arrays here. Sending them is what stops a
        // multi-party contract publishing with requiredSignatures: 1 and completing the moment
        // its author signs.
        if !participants.isEmpty { block["participants"] = participants }
        if !verifiers.isEmpty { block["verifiers"] = verifiers }
        // Recipients, not signers. The server routes these into feeds without raising
        // requiredSignatures — a certificate about you does not wait on you.
        if !witnesses.isEmpty { block["witnesses"] = witnesses }

        return block
    }

    /// The digest the server recomputes in `DocumentController.canonicalSubmitterDigest`.
    ///
    /// The unescaping is not cosmetic: `JSONSerialization` writes `\/` for a forward slash and
    /// the server strips those before hashing, so a handle or URL anywhere in the metadata
    /// makes the two digests disagree unless this does the same.
    ///
    /// Note for anyone reimplementing this outside Foundation — a web client, a test harness,
    /// the extractor: `.sortedKeys` sorts **case-insensitively**, not by ASCII code unit. It
    /// puts `requestedLabel` before `requestType`, where a plain byte sort does the opposite.
    /// Both ends of this contract go through Foundation so they agree by construction, but a
    /// reimplementation that sorts by bytes produces a digest the server refuses with "Author
    /// signature does not verify" — which reads like a key problem and is not one.
    /// `Scripts/envelope-contract-test.mjs` documents the working ordering.
    static func canonicalDigest(of object: [String: Any]) throws -> String {
        let bytes: Data
        do {
            bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        } catch {
            throw EnvelopeError.encodingFailed("Could not canonicalise envelope: \(error)")
        }
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw EnvelopeError.encodingFailed("Canonical envelope was not valid UTF-8.")
        }
        let canonical = text.replacingOccurrences(of: "\\/", with: "/")
        return SHA256.hash(data: Data(canonical.utf8))
            .compactMap { String(format: "%02x", $0) }
            .joined()
    }
}
