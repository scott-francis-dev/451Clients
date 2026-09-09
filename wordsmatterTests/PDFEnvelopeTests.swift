// PDFEnvelopeTests.swift
//
// The fixed-width signature hole for PDFs. What matters here is not that the code runs but
// that three specific things hold, because each is a way the scheme fails silently:
//
//   1. Signing does not change the file's length. If it does, PDF xref offsets shift and the
//      document invalidates its own signature.
//   2. The digest recomputed from the *signed* file equals the digest computed over the
//      unsigned file. That is the whole scheme; if it does not hold, nothing verifies.
//   3. The marker survives PDFKit's string encoding. This is the assumption most likely to be
//      wrong, so it is asserted directly rather than inferred from the other two passing.

import Testing
import Foundation
import CryptoKit
#if canImport(PDFKit)
import PDFKit
#endif
@testable import thesis

@MainActor
struct PDFEnvelopeTests {

    /// A real one-page PDF, built by PDFKit the way the app would produce one.
    private func blankPDF() throws -> Data {
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData) else {
            throw EnvelopeTestError.couldNotBuildPDF
        }
        var mediaBox = pageRect
        guard let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            throw EnvelopeTestError.couldNotBuildPDF
        }
        context.beginPDFPage(nil)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        context.fill(CGRect(x: 100, y: 400, width: 200, height: 50))
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    enum EnvelopeTestError: Error { case couldNotBuildPDF }

    /// Embedded-but-unsigned bytes, produced by the real `Server451PDFEnvelope.embed` — not by
    /// a copy of it here. The Secure Enclave is unavailable in a test process, so `make`'s
    /// signing step is the one thing these tests cannot drive; everything the scheme actually
    /// depends on goes through production code.
    private func embeddedPDF(title: String = "Hole test") throws -> Data {
        let block: [String: Any] = [
            "accessrights": "private",
            "authorDIDs": ["did:451:test"],
            "documentId": "77777777-7777-7777-7777-777777777777",
            "documentPublicKey": ["testpub"],
            "personaPublicKeys": ["testpub"],
            "title": title,
            "version": "1.0",
            "submitterSignature": String(repeating: Server451PDFEnvelope.padCharacter,
                                         count: Server451PDFEnvelope.signatureFieldWidth),
        ]
        return try Server451PDFEnvelope.embed(
            block: block,
            into: try blankPDF(),
            title: title,
            author: nil
        )
    }

    @Test func markerSurvivesPDFKitStringEncoding() throws {
        // The load-bearing assumption. PDFKit could have written the Info dictionary string as
        // a hex string or as UTF-16BE, either of which destroys the byte sequence the scheme
        // locates by. If this fails, the design needs its own metadata stream rather than an
        // Info dictionary entry — not a tweak.
        let data = try embeddedPDF()
        let marker = Data("\"submitterSignature\":\"".utf8)
        #expect(data.range(of: marker) != nil)
        #expect(data.range(of: Data("<x:xmpmeta".utf8)) != nil)
    }

    @Test func signingDoesNotChangeFileLength() throws {
        // If the length moves, every xref offset after the packet is wrong and the PDF breaks
        // its own signature. This is the reason for a fixed-width field at all.
        let unsigned = try embeddedPDF()
        let fakeSignature = String(repeating: "A", count: 96)   // a plausible base64 DER length
        let signed = try writeSignature(fakeSignature, into: unsigned)
        #expect(signed.count == unsigned.count)
    }

    @Test func digestFromSignedFileMatchesDigestOverUnsignedFile() throws {
        // The scheme in one assertion: what the signer hashed and what a verifier recomputes
        // from the shipped bytes are the same value.
        let unsigned = try embeddedPDF()
        let signerSaw = SHA256.hash(data: unsigned).compactMap { String(format: "%02x", $0) }.joined()

        let signed = try writeSignature(String(repeating: "A", count: 96), into: unsigned)
        let verifierRecomputes = try Server451PDFEnvelope.canonicalDigest(ofSignedPDF: signed)

        #expect(verifierRecomputes == signerSaw)
    }

    @Test func signatureRoundTripsWithThePadStripped() throws {
        let unsigned = try embeddedPDF()
        let signature = "MEUCIQDf" + String(repeating: "B", count: 80) + "=="
        let signed = try writeSignature(signature, into: unsigned)
        #expect(try Server451PDFEnvelope.embeddedSignature(inSignedPDF: signed) == signature)
    }

    @Test func tamperingWithPageContentBreaksTheDigest() throws {
        // The digest covers the whole file, not a byte range around the signature, so editing
        // anything outside the hole must change it. This is what makes an appended
        // incremental update — the classic PDF ByteRange attack — detectable.
        let unsigned = try embeddedPDF()
        let signed = try writeSignature(String(repeating: "A", count: 96), into: unsigned)
        let honest = try Server451PDFEnvelope.canonicalDigest(ofSignedPDF: signed)

        var tampered = signed
        tampered.append(contentsOf: Data("\n% appended revision\n".utf8))
        let afterTamper = try Server451PDFEnvelope.canonicalDigest(ofSignedPDF: tampered)

        #expect(afterTamper != honest)
    }

    @Test func embeddedBytesContainNoBackslashAndNoNonASCII() throws {
        // The two encoding hazards, asserted directly on the bytes.
        //
        // Backslash: PDFKit writes the Info value as a PDF literal string, which escapes `\`.
        // A single backslash in the JSON lands in the file as two, and the server — which
        // reads the packet out of the raw bytes — parses the doubled form. `—` becomes a
        // literal backslash-u-2-0-1-4, and an escaped quote terminates the JSON string early.
        //
        // Non-ASCII: a PDF string containing it is written as UTF-16BE and the ASCII marker
        // stops existing as a byte sequence.
        let data = try embeddedPDF(title: "Contrat de cession — Æthelred")

        guard let packet = extractXMPPacket(from: data) else {
            Issue.record("XMP packet not locatable the way the server locates it")
            return
        }
        #expect(!packet.contains("\\"))
        #expect(packet.allSatisfy { $0.isASCII })
        // And the non-ASCII really did get encoded, rather than the title being dropped.
        #expect(packet.contains("&#8212;"))   // em dash
        #expect(packet.contains("&#198;"))    // Æ
        #expect(data.range(of: Data("\"submitterSignature\":\"".utf8)) != nil)
    }

    @Test func theServerCanReadBackWhatWeEmbedded() throws {
        // Interop, not internals. This walks the server's own path: byte-scan for the packet,
        // parse it with XMLParser (which is what resolves the numeric character references),
        // then JSON-parse the element text the way the fixed XMPParserDelegate does.
        let title = "Contrat de cession — Æthelred"
        let data = try embeddedPDF(title: title)

        guard let packet = extractXMPPacket(from: data) else {
            Issue.record("XMP packet not locatable the way the server locates it")
            return
        }
        guard let text = parseElementText(named: "dc451:metadata", inXML: packet) else {
            Issue.record("451 block not found by XMLParser")
            return
        }

        let parsed = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        #expect(parsed?["documentId"] as? String == "77777777-7777-7777-7777-777777777777")
        #expect(parsed?["accessrights"] as? String == "private")
        // The numeric references resolved back to the original string.
        #expect(parsed?["title"] as? String == title)
        // And the hole is the declared width, which is what the digest scheme depends on.
        #expect((parsed?["submitterSignature"] as? String)?.count
                == Server451PDFEnvelope.signatureFieldWidth)
    }

    @Test func aValueNeedingAJSONEscapeIsRefusedRatherThanCorrupted() throws {
        // A title with a quote has no backslash-free JSON spelling, and PDF encoding would
        // corrupt the escape. Refusing beats publishing a block that parses to the wrong text.
        #expect(throws: Server451PDFEnvelope.EnvelopeError.self) {
            _ = try Server451PDFEnvelope.embed(
                block: ["documentId": "x", "title": "The \"Sealed\" Contract"],
                into: try self.blankPDF(),
                title: nil,
                author: nil
            )
        }
    }

    // MARK: - The server's own extraction path, replicated

    /// `MetadataExtractor.extractXMPMetadata`: a literal byte scan, not an XML-aware search.
    private func extractXMPPacket(from data: Data) -> String? {
        guard let start = data.range(of: Data("<x:xmpmeta".utf8)),
              let end = data.range(of: Data("</x:xmpmeta>".utf8),
                                   in: start.upperBound..<data.endIndex) else { return nil }
        return String(data: data.subdata(in: start.lowerBound..<end.upperBound), encoding: .utf8)
    }

    private func parseElementText(named name: String, inXML xml: String) -> String? {
        final class Collector: NSObject, XMLParserDelegate {
            let wanted: String
            var current = ""
            var found: String?
            init(wanted: String) { self.wanted = wanted }
            func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?,
                        qualifiedName q: String?, attributes: [String: String]) { current = "" }
            func parser(_ p: XMLParser, foundCharacters s: String) { current += s }
            func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?,
                        qualifiedName q: String?) {
                if e == wanted { found = current }
                current = ""
            }
        }
        let collector = Collector(wanted: name)
        let parser = XMLParser(data: Data(xml.utf8))
        parser.delegate = collector
        guard parser.parse() else { return nil }
        return collector.found
    }

    @Test func aSecondMarkerIsRefusedRatherThanGuessedAt() throws {
        // "Pick the first one" would be an attacker's parameter: append a second field and
        // choose which one gets verified.
        var data = try embeddedPDF()
        let decoy = "\"submitterSignature\":\""
            + String(repeating: Server451PDFEnvelope.padCharacter,
                     count: Server451PDFEnvelope.signatureFieldWidth) + "\""
        data.append(contentsOf: Data(decoy.utf8))
        #expect(throws: Server451PDFEnvelope.EnvelopeError.self) {
            _ = try Server451PDFEnvelope.canonicalDigest(ofSignedPDF: data)
        }
    }

    /// The real locate-and-overwrite path, which is what `make` calls after signing.
    private func writeSignature(_ signature: String, into data: Data) throws -> Data {
        try Server451PDFEnvelope.writeSignature(signature, into: data)
    }
}

