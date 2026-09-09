//
//  Server451PDFEnvelope.swift
//  451Clients
//
//  Publishes a PDF that carries its own signed 451 metadata block.
//
//  ── The problem this exists to solve ────────────────────────────────────────────────────
//
//  For a non-JSON document the submitter digest is SHA-256 of the whole file. But the
//  signature lives *inside* that file, in the XMP packet. You cannot sign bytes that contain
//  the signature: writing the signature changes the bytes it was computed over.
//
//  The JSON path dodges this by blanking `submitterSignature` and re-serialising — the field's
//  width is free to change because nothing downstream depends on byte offsets.
//
//  A PDF cannot do that. Its cross-reference table stores absolute byte offsets, and the xref
//  lives *outside* the XMP packet. Growing the signature by one character shifts every object
//  after it, invalidating offsets the hash covers. A PDF that re-serialised after signing
//  would break its own signature.
//
//  ── The scheme ─────────────────────────────────────────────────────────────────────────
//
//  A fixed-width hole, which is the same shape PDF's own signature standard uses for the same
//  reason. `submitterSignature` is always exactly `signatureFieldWidth` characters in the
//  embedded bytes:
//
//    before signing   "submitterSignature":"............................…"   (all pad chars)
//    after signing    "submitterSignature":"MEUCIQDf…==........................"
//
//    digest = SHA-256( entire PDF, with those N characters restored to pad chars )
//
//  Writing the signature never changes the file's length, so no offset moves. And because the
//  digest covers the *whole* file rather than a byte range with a hole cut around the
//  signature, an appended incremental update breaks it — which is the classic attack on
//  PDF ByteRange signatures, and this is not vulnerable to it.
//
//  Everything except the signature's own characters is signed: page content, the PDF Info
//  dictionary, and every other field in the XMP packet. Excising the whole packet instead
//  would have left the authoring tool's title and author unsigned and freely editable after
//  the fact.
//
//  ── Padding ────────────────────────────────────────────────────────────────────────────
//
//  The pad character is `.` — deliberately not in the base64 alphabet, so stripping the pad
//  is unambiguous, and deliberately not whitespace, because the server's XMP parser trims
//  whitespace off element text and would eat it.
//
//  ── Interop ────────────────────────────────────────────────────────────────────────────
//
//  The server must mirror `canonicalDigest(ofSignedPDF:)` to verify. See
//  `Documentation/PDF_SUBMITTER_SIGNATURE_SPEC.md` for the wire contract on its own terms.
//
//  NOT YET WIRED INTO THE PUBLISH PATH. The server verifies non-JSON documents by hashing the
//  whole file, which this deliberately does not match — a PDF built here reaches signature
//  verification and fails it until the server restores the hole first. Flipping it on is one
//  call site in `DocumentSigningService`; see the note there.
//

import Foundation
import CryptoKit
#if canImport(PDFKit)
import PDFKit
#endif

public enum Server451PDFEnvelope {

    public enum EnvelopeError: Error, CustomStringConvertible {
        case pdfUnreadable
        case pdfWriteFailed
        case signatureTooLong(Int)
        case holeNotFound
        case holeAmbiguous(Int)
        case signingFailed(String)
        case encodingFailed(String)
        case unencodableMetadata(String)

        public var description: String {
            switch self {
            case .pdfUnreadable:
                return "Not a readable PDF."
            case .pdfWriteFailed:
                return "PDFKit could not write the PDF back out."
            case .signatureTooLong(let n):
                return "Signature is \(n) characters, which does not fit the "
                    + "\(Server451PDFEnvelope.signatureFieldWidth)-character field."
            case .holeNotFound:
                return "The signature hole is not present verbatim in the written PDF. PDFKit "
                    + "re-encoded the metadata string, so the signature cannot be written in "
                    + "place without shifting byte offsets."
            case .holeAmbiguous(let n):
                return "Found \(n) signature holes; expected exactly one."
            case .signingFailed(let why):
                return "Could not sign: \(why)"
            case .encodingFailed(let why):
                return "Could not encode: \(why)"
            case .unencodableMetadata(let why):
                return why
            }
        }
    }

    /// Width of the `submitterSignature` value as embedded, in characters.
    ///
    /// A DER-encoded P-256 signature is at most 72 bytes, so at most 96 base64 characters.
    /// 128 leaves room without being worth compressing.
    public static let signatureFieldWidth = 128

    /// Not in the base64 alphabet (so the pad strips unambiguously) and not whitespace (so the
    /// server's XMP parser, which trims element text, cannot eat it).
    public static let padCharacter: Character = "."

    /// The byte sequence that locates the field. Present verbatim in the written PDF or the
    /// build fails loudly — see `EnvelopeError.holeNotFound`.
    private static let fieldMarker = "\"submitterSignature\":\""

    // MARK: - Building

    /// Embeds the 451 metadata block into `pdfData` and signs the result in place.
    ///
    /// The returned bytes are exactly what should be POSTed: the signature is already written
    /// into the XMP packet, and the file's length is identical to the unsigned form.
    public static func make(
        pdfData: Data,
        metadata: DocumentMetadata451,
        author: Persona,
        accessRights: Server451DocumentEnvelope.AccessRights,
        signingPolicy: String? = nil,
        requestedAccessCode: String? = nil,
        participants: [String] = [],
        verifiers: [String] = [],
        witnesses: [String] = []
    ) throws -> Data {

        var block = try Server451DocumentEnvelope.metadataBlock(
            metadata: metadata,
            author: author,
            accessRights: accessRights,
            signingPolicy: signingPolicy,
            requestedAccessCode: requestedAccessCode,
            participants: participants,
            verifiers: verifiers,
            witnesses: witnesses
        )

        // Reserve the hole. From here the field's width is fixed and must never change.
        block["submitterSignature"] = String(repeating: padCharacter, count: signatureFieldWidth)

        let unsigned = try embed(
            block: block,
            into: pdfData,
            title: metadata.title,
            author: metadata.author
        )

        // The digest is over the bytes exactly as built — the hole is already in its
        // pad-character state, so no restoration is needed on this side.
        let digest = sha256Hex(unsigned)

        let message = "451-SUBMIT:\(author.id):\(accessRights.rawValue):\(digest)"
        let encoded: String
        do {
            let signature = try SecureEnclaveKeyStore.sign(Data(message.utf8), for: author.id)
            encoded = Data(signature.derRepresentation).base64EncodedString()
        } catch {
            throw EnvelopeError.signingFailed(
                "Could not sign as \(author.id). A document must be signed by its author: \(error)")
        }
        return try writeSignature(encoded, into: unsigned)
    }

    /// Overwrites the reserved hole with `encoded`, padded to the field width.
    ///
    /// Same length in, same length out — that invariant is the whole reason the field is
    /// fixed-width, so it is enforced here rather than trusted.
    static func writeSignature(_ encoded: String, into unsigned: Data) throws -> Data {
        guard encoded.count <= signatureFieldWidth else {
            throw EnvelopeError.signatureTooLong(encoded.count)
        }
        let holeRange = try locateSignatureValue(in: unsigned)
        var signed = unsigned
        signed.replaceSubrange(holeRange, with: Data(pad(encoded).utf8))
        return signed
    }

    // MARK: - Verifying

    /// Recomputes the digest the submitter signed: restore the hole, then hash the whole file.
    ///
    /// This is the function the server must mirror.
    public static func canonicalDigest(ofSignedPDF data: Data) throws -> String {
        let range = try locateSignatureValue(in: data)
        var holed = data
        let hole = String(repeating: padCharacter, count: signatureFieldWidth)
        holed.replaceSubrange(range, with: Data(hole.utf8))
        return sha256Hex(holed)
    }

    /// The base64 signature carried in a signed PDF, with the pad stripped.
    public static func embeddedSignature(inSignedPDF data: Data) throws -> String {
        let range = try locateSignatureValue(in: data)
        guard let field = String(data: data.subdata(in: range), encoding: .utf8) else {
            throw EnvelopeError.encodingFailed("Signature field is not valid UTF-8.")
        }
        return String(field.reversed().drop { $0 == padCharacter }.reversed())
    }

    // MARK: - Internals

    private static func pad(_ value: String) -> String {
        value + String(repeating: padCharacter, count: signatureFieldWidth - value.count)
    }

    /// Byte range of the signature *value* — the characters between the quotes, not the quotes.
    ///
    /// Requires exactly one occurrence. More than one means something else in the document
    /// carries the same marker, and picking the first would be an attacker's parameter.
    private static func locateSignatureValue(in data: Data) throws -> Range<Data.Index> {
        let marker = Data(fieldMarker.utf8)
        var found: [Range<Data.Index>] = []
        var searchFrom = data.startIndex
        while let hit = data.range(of: marker, in: searchFrom..<data.endIndex) {
            let valueStart = hit.upperBound
            let valueEnd = data.index(valueStart, offsetBy: signatureFieldWidth)
            guard valueEnd <= data.endIndex else { break }
            // The field must be exactly the declared width, so a closing quote has to sit
            // immediately after it. Anything else means the width contract was not honoured.
            if valueEnd < data.endIndex, data[valueEnd] == UInt8(ascii: "\"") {
                found.append(valueStart..<valueEnd)
            }
            searchFrom = hit.upperBound
        }
        guard !found.isEmpty else { throw EnvelopeError.holeNotFound }
        guard found.count == 1 else { throw EnvelopeError.holeAmbiguous(found.count) }
        return found[0]
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).compactMap { String(format: "%02x", $0) }.joined()
    }

    /// XML-escapes the block and rewrites every non-ASCII scalar as an XML *numeric character
    /// reference* — `&#8212;` rather than JSON's `—`.
    ///
    /// Two things have to be true at once, and this is the only spelling that does both:
    ///
    ///  * The file must stay pure ASCII. A PDF string containing non-ASCII is written as
    ///    UTF-16BE, every character becomes two bytes, and the `"submitterSignature":"` marker
    ///    this scheme locates by stops existing as a byte sequence.
    ///  * The JSON must contain no backslash, because PDF literal-string encoding doubles it.
    ///
    /// A numeric reference is ASCII, needs no backslash, and the XML parser resolves it back to
    /// the original character before the JSON is ever parsed — so the server sees the real
    /// string and never learns this happened.
    private static func xmlEscaped(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar {
            case "&": out.append(contentsOf: "&amp;".unicodeScalars)
            case "<": out.append(contentsOf: "&lt;".unicodeScalars)
            case ">": out.append(contentsOf: "&gt;".unicodeScalars)
            // Not XML's business — PDF's. A literal string escapes `(` and `)` as well as
            // backslash, so a title like "Contract (Draft)" would arrive with backslashes in
            // it. Numeric references keep them out of the PDF string entirely.
            case "(": out.append(contentsOf: "&#40;".unicodeScalars)
            case ")": out.append(contentsOf: "&#41;".unicodeScalars)
            default:
                if scalar.isASCII {
                    out.append(scalar)
                } else {
                    out.append(contentsOf: "&#\(scalar.value);".unicodeScalars)
                }
            }
        }
        return String(out)
    }

    /// Serialises the block, wraps it in an XMP packet, and writes it into the PDF.
    ///
    /// The packet is written through PDFKit's Info dictionary, which is what makes it land in
    /// the file as literal bytes the server's byte-scanning extractor can find. The build
    /// fails rather than ships if those bytes did not survive verbatim.
    static func embed(
        block: [String: Any],
        into pdfData: Data,
        title: String?,
        author: String?
    ) throws -> Data {
        let blockJSON: String
        do {
            let bytes = try JSONSerialization.data(withJSONObject: block, options: [.sortedKeys])
            guard let text = String(data: bytes, encoding: .utf8) else {
                throw EnvelopeError.encodingFailed("Metadata block was not valid UTF-8.")
            }
            // The server strips these before hashing the JSON path; keeping the embedded form
            // free of them means the block reads the same in both places.
            blockJSON = text.replacingOccurrences(of: "\\/", with: "/")
        } catch let error as EnvelopeError {
            throw error
        } catch {
            throw EnvelopeError.encodingFailed("Could not serialise metadata block: \(error)")
        }

        // PDFKit writes the Info dictionary value as a PDF *literal string*, which escapes
        // backslashes — `—` is written to the file as `\\u2014`. The server reads the
        // packet out of the raw bytes, so it would parse the doubled form and get a literal
        // backslash where a character belonged, or, for an escaped quote, a JSON string that
        // terminates early. Quotes themselves are safe: PDF literals escape only `\`, `(`
        // and `)`.
        //
        // So the embedded JSON must contain no backslash at all. Non-ASCII is handled below
        // without one. What is left is values carrying a quote, a backslash or a control
        // character — JSON has no backslash-free spelling for those, and silently mangling a
        // title is worse than refusing it.
        if let offender = blockJSON.first(where: { $0 == "\\" }) {
            _ = offender
            throw EnvelopeError.unencodableMetadata(
                "A metadata value contains a character JSON must backslash-escape (a quote, a "
                + "backslash, or a control character). PDF literal-string encoding doubles that "
                + "backslash and corrupts the embedded block, so this is refused rather than "
                + "published wrong. Carrying such values needs a real XMP metadata stream "
                + "instead of an Info dictionary entry — see the spec's \"Not covered\".")
        }

        let xmp = xmpPacket(containing: blockJSON)

        #if canImport(PDFKit)
        guard let document = PDFDocument(data: pdfData) else {
            throw EnvelopeError.pdfUnreadable
        }
        var attributes = document.documentAttributes ?? [:]
        if let title {
            attributes[PDFDocumentAttribute.titleAttribute.rawValue] = title
        }
        if let author {
            attributes[PDFDocumentAttribute.authorAttribute.rawValue] = author
        }
        attributes["451:metadata"] = xmp
        document.documentAttributes = attributes

        guard let written = document.dataRepresentation() else {
            throw EnvelopeError.pdfWriteFailed
        }
        return written
        #else
        throw EnvelopeError.pdfUnreadable
        #endif
    }

    /// The XMP packet. Shape matches what the server's byte scan looks for: it locates
    /// `<x:xmpmeta` … `</x:xmpmeta>` literally, then parses that subrange as XML.
    ///
    /// Only `<` and `>` are escaped. Quotes are left alone deliberately — the field marker
    /// this scheme locates by depends on `"submitterSignature":"` surviving verbatim.
    private static func xmpPacket(containing blockJSON: String) -> String {
        let escaped = xmlEscaped(blockJSON)
        // Deliberately one line. PDFKit writes a literal newline inside a PDF string as the
        // octal escape `\012` — so a pretty-printed packet arrives full of backslashes and
        // the XML no longer parses. Whitespace carries no meaning here anyway.
        return "<?xpacket begin=\"\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>"
            + "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">"
            + "<rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">"
            + "<rdf:Description rdf:about=\"\" xmlns:dc451=\"http://451.io/metadata/1.0/\">"
            + "<dc451:metadata>\(escaped)</dc451:metadata>"
            + "</rdf:Description></rdf:RDF></x:xmpmeta>"
            + "<?xpacket end=\"w\"?>"
    }
}
