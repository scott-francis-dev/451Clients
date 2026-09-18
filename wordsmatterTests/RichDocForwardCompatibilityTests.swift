// RichDocForwardCompatibilityTests.swift
// Pins the two properties that let a RichDoc written by a newer client survive an older reader.
// The format is expected to grow the rest of RTF's formatting plus equations, charts, columnar
// data, 3D scenes and a presentation form, so documents from the future are the normal case, not
// an edge one.
//
//   1. An unrecognised vocabulary term decodes to .unknown(raw) and re-encodes as that raw string.
//      Before this, BlockType/ObjectKind were plain String enums: one unknown value threw and took
//      the whole document with it, prose included.
//
//   2. An unrecognised field is preserved in `extra` and written back out. Without it,
//      decode-then-encode silently deletes content the reader never understood — which on an
//      attestation platform means different bytes, a different hash, and a broken signature.
//
// The one documented exception is pinned too: the Inline envelope around a text/object run keeps
// only `kind` and its payload, because the enum case has nowhere else to put things.

import Testing
import Foundation
@testable import thesis

@Suite("RichDoc forward compatibility")
struct RichDocForwardCompatibilityTests {

    /// A document from a client several versions ahead: a table block, a 3D object, a footnote
    /// inline, richer character formatting, and unknown fields at every level.
    static let futureDocument = """
    {"version":7,"docTitle":"from tomorrow","blocks":[
     {"id":"a","type":"paragraph","align":"natural","indent":36,"inlines":[
       {"kind":"text","text":{"text":"E=mc","lang":"en",
         "attrs":{"bold":true,"superscript":true,"letterSpacing":1.5}}}]},
     {"id":"b","type":"table","columns":3,"inlines":[
       {"kind":"text","text":{"text":"cell","attrs":{}}}]},
     {"id":"c","type":"listItem","list":"roman","inlines":[
       {"kind":"object","object":{"id":"o","kind":"model3d","alt":"a lattice",
         "size":{"width":10,"height":20,"depth":30},"rotation":[0,1,0]}},
       {"kind":"footnote","ref":"fn-1","marker":"*"}]}]}
    """

    static func decodeFuture() throws -> RichDoc {
        try JSONDecoder().decode(RichDoc.self, from: Data(futureDocument.utf8))
    }

    static func encode(_ doc: RichDoc) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(doc), as: UTF8.self)
    }

    // MARK: - 1. Unknown vocabulary is carried, not fatal

    @Test("a document full of unknown terms still decodes, whole")
    func futureDocumentDecodes() throws {
        let doc = try Self.decodeFuture()
        #expect(doc.blocks.count == 3)
        // The point of the exercise: prose beside an undrawable block is still readable.
        if case .text(let run) = doc.blocks[0].inlines[0] {
            #expect(run.text == "E=mc")
        } else {
            Issue.record("first inline should be text")
        }
    }

    @Test("unknown terms keep their raw string and are flagged")
    func unknownTermsCarried() throws {
        let doc = try Self.decodeFuture()
        #expect(doc.blocks[1].type == .unknown("table"))
        #expect(doc.blocks[1].type.isUnknown)
        #expect(doc.blocks[2].list == .unknown("roman"))
        #expect(doc.blocks[0].align == .unknown("natural"))

        guard case .object(let object) = doc.blocks[2].inlines[0] else {
            Issue.record("expected an object inline"); return
        }
        #expect(object.kind == .unknown("model3d"))
        #expect(object.alt == "a lattice")   // known fields beside it are untouched
    }

    @Test("a known term is not mistaken for an unknown one")
    func knownTermsNotFlagged() throws {
        // RawRepresentable supplies an == that compares raw strings, so .unknown("paragraph")
        // equals .paragraph. isUnknown has to switch on the case, and this is the regression.
        #expect(BlockType.paragraph.isUnknown == false)
        #expect(ObjectKind.image.isUnknown == false)
        #expect(ListType.bullet.isUnknown == false)
        #expect(TextAlignment.left.isUnknown == false)
        #expect(BlockType.unknown("table").isUnknown)
    }

    @Test("an inline kind with no case is preserved entire")
    func unknownInlineKind() throws {
        let doc = try Self.decodeFuture()
        guard case .unknown(let kind, let payload) = doc.blocks[2].inlines[1] else {
            Issue.record("expected an unknown inline"); return
        }
        #expect(kind == "footnote")
        #expect(payload["ref"] == .string("fn-1"))
        #expect(payload["marker"] == .string("*"))
    }

    @Test("version is carried and advertised, not enforced")
    func versionCarried() throws {
        let doc = try Self.decodeFuture()
        #expect(doc.version == 7)
        #expect(doc.isFromNewerSchema)
        // Decoding still succeeded — the structural rules are what keep it readable, not the number.
    }

    // MARK: - 2. Unknown fields survive the round trip

    @Test("every unknown field is written back out")
    func roundTripKeepsUnknownFields() throws {
        let out = try Self.encode(try Self.decodeFuture())
        for field in ["docTitle", "indent", "columns", "depth", "rotation",
                      "superscript", "letterSpacing", "lang"] {
            #expect(out.contains(field), "lost \(field) on re-encode")
        }
        for term in ["table", "model3d", "roman", "natural", "footnote"] {
            #expect(out.contains("\"\(term)\""), "lost vocabulary term \(term)")
        }
    }

    @Test("re-encoding is stable, so a hash does not drift")
    func roundTripIsIdempotent() throws {
        let first = try Self.decodeFuture()
        let once = try Self.encode(first)
        let second = try JSONDecoder().decode(RichDoc.self, from: Data(once.utf8))
        #expect(second == first)
        #expect(try Self.encode(second) == once)
    }

    @Test("a stale extra can never shadow a field that has since become real")
    func extraNeverShadowsDeclaredField() throws {
        var block = Block(id: "x", type: .paragraph)
        block.extra = ["type": .string("evil"), "newThing": .number(1)]
        let out = try Self.encode(RichDoc(blocks: [block]))
        #expect(out.contains("\"type\":\"paragraph\""))
        #expect(!out.contains("evil"))
        #expect(out.contains("newThing"))
    }

    @Test("the Inline envelope's documented lossy spot stays documented")
    func inlineEnvelopeExtrasAreNotPreserved() throws {
        // Deliberate, not an oversight: `.text`/`.object` have nowhere to store envelope fields.
        // Inline-level metadata belongs on the run. If this ever starts passing, Inline gained
        // somewhere to put it and the comment in RichDoc.swift should stop saying otherwise.
        let json = #"""
        {"version":1,"blocks":[{"id":"a","type":"paragraph","inlines":[
         {"kind":"text","envelopeField":"dropped","text":{"text":"hi","attrs":{}}}]}]}
        """#
        let doc = try JSONDecoder().decode(RichDoc.self, from: Data(json.utf8))
        #expect(!(try Self.encode(doc)).contains("envelopeField"))
    }

    // MARK: - Today's documents are unaffected

    @Test("an ordinary document gains nothing and loses nothing")
    func presentDayDocumentUnchanged() throws {
        let doc = RichDoc(blocks: [
            Block(type: .heading, level: 2,
                  inlines: [.text(TextRun(text: "hi", attrs: Attributes(bold: true)))])
        ])
        let out = try Self.encode(doc)
        #expect(!out.contains("extra"))     // empty extras are never emitted
        #expect(try JSONDecoder().decode(RichDoc.self, from: Data(out.utf8)) == doc)
    }
}
