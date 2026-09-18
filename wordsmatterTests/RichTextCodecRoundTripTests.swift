// RichTextCodecRoundTripTests.swift
// Pins that opening and saving a document leaves it alone.
//
// The editor's cycle is RichDoc -> NSAttributedString -> RichDoc, and it ran every time a page was
// opened and flushed. It was not stable: `paragraphRange(for:)` includes the paragraph's trailing
// newline, so each block came back carrying "\n" inside its own text, and `makeAttributedString`
// then put a *separator* newline between blocks on top of it. One extra blank line per paragraph
// per open, compounding — a script pasted in and reopened a few times pulls itself apart.
//
// These tests run the cycle repeatedly rather than once, because a single pass looks fine.

import Testing
import Foundation
@testable import thesis

@Suite("RichTextCodec round trip")
struct RichTextCodecRoundTripTests {

    static func cycle(_ doc: RichDoc, times: Int = 1) -> RichDoc {
        var current = doc
        for _ in 0..<times {
            current = RichTextCodec.makeRichDoc(from: RichTextCodec.makeAttributedString(from: current))
        }
        return current
    }

    static let threeParagraphs = RichDoc(blocks: [
        Block(id: "a", inlines: [.text(TextRun(text: "Welcome to Just the Good Stuff."))]),
        Block(id: "b", inlines: [.text(TextRun(text: "A Bible study for skeptics."))]),
        Block(id: "c", inlines: [.text(TextRun(text: "So about a year ago I went on a journey."))]),
    ])

    @Test("re-opening a document does not multiply its paragraphs")
    func blockCountIsStable() {
        for pass in 1...6 {
            let result = Self.cycle(Self.threeParagraphs, times: pass)
            #expect(result.blocks.count == 3, "after \(pass) open/save cycles")
        }
    }

    @Test("a block never swallows its own paragraph terminator")
    func noNewlinesInsideBlocks() {
        let result = Self.cycle(Self.threeParagraphs, times: 3)
        for block in result.blocks {
            for inline in block.inlines {
                if case .text(let run) = inline {
                    #expect(!run.text.contains("\n"),
                            "block \(block.id) carries a newline: \(run.text.debugDescription)")
                }
            }
        }
    }

    @Test("the text survives intact")
    func textPreserved() {
        let result = Self.cycle(Self.threeParagraphs, times: 4)
        let text = result.blocks.flatMap(\.inlines).compactMap { inline -> String? in
            if case .text(let run) = inline { return run.text }
            return nil
        }.joined()
        #expect(text.contains("Welcome to Just the Good Stuff."))
        #expect(text.contains("A Bible study for skeptics."))
        #expect(text.contains("So about a year ago I went on a journey."))
    }

    @Test("the cycle reaches a fixed point after one pass")
    func cycleIsIdempotent() {
        // The real property: whatever the first pass normalises to, every later pass must agree,
        // or the file drifts for as long as someone keeps opening it.
        let once = Self.cycle(Self.threeParagraphs, times: 1)
        let twice = Self.cycle(Self.threeParagraphs, times: 2)
        let five = Self.cycle(Self.threeParagraphs, times: 5)
        #expect(once.blocks.count == twice.blocks.count)
        #expect(twice.blocks.count == five.blocks.count)
    }

    @Test("a deliberately blank paragraph is kept, not multiplied")
    func blankParagraphSurvivesWithoutBreeding() {
        let doc = RichDoc(blocks: [
            Block(id: "a", inlines: [.text(TextRun(text: "Before."))]),
            Block(id: "blank", inlines: [.text(TextRun(text: ""))]),
            Block(id: "c", inlines: [.text(TextRun(text: "After."))]),
        ])
        #expect(Self.cycle(doc, times: 4).blocks.count == 3)
    }

    @Test("an empty document stays empty")
    func emptyDocument() {
        #expect(Self.cycle(RichDoc(blocks: []), times: 3).blocks.isEmpty)
    }
}
