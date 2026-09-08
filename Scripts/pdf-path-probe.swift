// Does Signator's binary (PDF) publish path satisfy the server's metadata contract?
//
// Replicates DocumentMetadataEmbedder.embedIntoPDF + generateXMP verbatim, then POSTs the
// result to /api/document/submit the way DocumentSigningService.uploadDocument does.
//
// Reading the status code is enough to answer it, and no persona is needed:
//
//   400 "missing accessrights"  -> metadata extraction produced nothing. The path is broken.
//   403 "no such persona"       -> metadata extracted fine; it only failed on the fake DID.
//
// Run on the mini:
//   DEVELOPER_DIR=/Applications/Xcode-beta.app/Contents/Developer xcrun swift pdf-path-test.swift

import Foundation
import PDFKit

let base = "http://127.0.0.1:8883"

// ---- the metadata block the envelope would carry, with every key the server requires ----
let metadataJSON = """
{"accessrights":"private","authorDIDs":["did:451:test"],"documentId":"77777777-7777-7777-7777-777777777777","documentPublicKey":["testpub"],"personaPublicKeys":["testpub"],"title":"PDF path probe","version":"1.0"}
"""

// ---- generateXMP, copied from DocumentMetadataEmbedding.swift ----
let xmp = """
<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
    <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
        <rdf:Description rdf:about=""
            xmlns:dc451="http://451.io/metadata/1.0/">
            <dc451:metadata>\(metadataJSON.replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;"))</dc451:metadata>
        </rdf:Description>
    </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>
"""

// ---- a blank one-page PDF to embed into ----
let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
let raw = NSMutableData()
guard let consumer = CGDataConsumer(data: raw as CFMutableData),
      let ctx = CGContext(consumer: consumer, mediaBox: [pageRect].withUnsafeBufferPointer({ $0.baseAddress }), nil) else {
    print("could not create PDF context"); exit(1)
}
ctx.beginPDFPage(nil)
ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
ctx.fill(CGRect(x: 100, y: 400, width: 200, height: 20))
ctx.endPDFPage()
ctx.closePDF()

guard let pdfDocument = PDFDocument(data: raw as Data) else {
    print("could not open generated PDF"); exit(1)
}

// ---- embedIntoPDF, copied verbatim ----
var pdfMetadata: [String: Any] = [:]
pdfMetadata[PDFDocumentAttribute.titleAttribute.rawValue] = "PDF path probe"
pdfMetadata[PDFDocumentAttribute.authorAttribute.rawValue] = "did:451:test"
pdfMetadata[PDFDocumentAttribute.subjectAttribute.rawValue] = "probe"
pdfMetadata["451:metadata"] = xmp
pdfDocument.documentAttributes = pdfMetadata

guard let embedded = pdfDocument.dataRepresentation() else {
    print("could not re-serialise PDF"); exit(1)
}

let bytes = [UInt8](embedded.prefix(5))
let header = String(bytes: bytes, encoding: .ascii) ?? "?"
print("embedded PDF: \(embedded.count) bytes, header \"\(header)\"")
let asText = String(data: embedded, encoding: .isoLatin1) ?? ""
print("xpacket present in bytes: \(asText.contains("xpacket"))")
print("dc451:metadata present in bytes: \(asText.contains("dc451:metadata"))")

// ---- POST it the way uploadDocument does for embedded metadata ----
var req = URLRequest(url: URL(string: "\(base)/api/document/submit")!)
req.httpMethod = "POST"
req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
req.setValue("probe.pdf", forHTTPHeaderField: "X-Original-Filename")
req.setValue("embedded", forHTTPHeaderField: "X-Metadata-Location")
req.setValue("did:451:test", forHTTPHeaderField: "X-Author-DID")
req.setValue("did:451:test", forHTTPHeaderField: "X-Submitter-DID")
req.httpBody = embedded

let sem = DispatchSemaphore(value: 0)
URLSession.shared.dataTask(with: req) { data, response, error in
    defer { sem.signal() }
    if let error { print("request failed: \(error)"); return }
    let code = (response as? HTTPURLResponse)?.statusCode ?? -1
    let body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
    print("\nHTTP \(code)")
    print(body.prefix(320))
    print("")
    switch code {
    case 200: print("VERDICT: the PDF path publishes.")
    case 403: print("VERDICT: metadata extracted fine — only the fake DID was refused. Path works.")
    case 400: print("VERDICT: metadata was NOT extracted. The binary path is broken.")
    default:  print("VERDICT: unexpected status, read the body above.")
    }
}.resume()
sem.wait()
