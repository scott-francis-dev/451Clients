import Foundation

//
//  RichDoc.swift
//  451Clients
//
//  The 451 rich-text schema: a JSON encoding of a styled document as blocks of runs.
//
//  Lived in thesis/ until now, which made it look like editor code. It is not — it is the format
//  `Document451Page.richTextJSON` carries, and the shared layer could hold a 451 document without
//  being able to read a single page of it (`Document451RichText` was a stub saying "Thesis app
//  implements this"). Moved here so the envelope and its contents sit together.
//
//  Still live, not historical: `DocumentBlock.encodeBlocks` in thesis's *current* block editor
//  routes every text block through this schema, and `VariableIngest.swift` walks `TextRun.attrs`
//  at publish time to emit the variable objects that reach the server's object index.
//
//  The NSAttributedString bridge (`RichTextCodec`) stays in thesis. Reading a document needs the
//  schema; editing one needs the editor, and the codec is bound to `RichTextAttachment` and the
//  platform font/colour types.
//
//
//  Forward compatibility
//  ---------------------
//  This format is expected to grow a long way past what it expresses today — the rest of RTF's
//  paragraph and character formatting, plus equations, graphs, charts, columnar data, 3D scenes,
//  and a presentation form. Documents written by a newer client will reach older ones, and on a
//  platform built on attestation that has to be survivable. Two rules make it so:
//
//  1. **An unrecognised vocabulary term is carried, not fatal.** `BlockType`, `ObjectKind`,
//     `ListType` and `TextAlignment` decode anything into `.unknown(raw)` and re-encode the
//     original string. A reader that meets a `"table"` block it cannot draw loses that block's
//     appearance — not the document, and not the prose around it. These were plain `String` enums,
//     where one unknown value threw and took the whole page with it.
//
//  2. **An unrecognised field is preserved, not dropped.** Every type here keeps undeclared JSON
//     it was given in `extra` and writes it back out. Without this, decode-then-encode silently
//     deletes whatever the reader did not understand: a client that opened and saved a document
//     containing a 3D scene would hand back different bytes, a different hash, and a broken
//     signature — having destroyed content it never showed anyone.
//
//     One exception, and it is deliberate: the `Inline` envelope around a `text` or `object` run
//     keeps only `kind` and the payload, because the enum case has nowhere to store more. Put
//     inline-level metadata on the run itself. See the note on `Inline`.
//
//  Both rules are verified by `wordsmatterTests/RichDocForwardCompatibilityTests.swift`, including
//  that exception. The practical rule when extending: adding a *field* is safe for every existing
//  reader; adding a *case* is safe only because of (1), so keep raw strings stable once published.
//

// MARK: - Preserving unknown JSON

/// A coding key that can stand for any field name, so a container can be asked what it actually
/// holds rather than only what we thought to declare.
public struct DynamicCodingKey: CodingKey {
    public var stringValue: String
    public var intValue: Int? { nil }
    public init(stringValue: String) { self.stringValue = stringValue }
    public init?(intValue: Int) { nil }
    public init(_ stringValue: String) { self.stringValue = stringValue }
}

extension KeyedDecodingContainer where Key == DynamicCodingKey {
    fileprivate func decodeIfPresent<T: Decodable>(_ type: T.Type, _ name: String) throws -> T? {
        try decodeIfPresent(type, forKey: DynamicCodingKey(name))
    }

    /// Everything in the payload that is not one of `known`, kept verbatim.
    fileprivate func extraFields(besides known: Set<String>) -> [String: JSONValue] {
        var extra: [String: JSONValue] = [:]
        for key in allKeys where !known.contains(key.stringValue) {
            if let value = try? decode(JSONValue.self, forKey: key) {
                extra[key.stringValue] = value
            }
        }
        return extra
    }
}

extension KeyedEncodingContainer where Key == DynamicCodingKey {
    fileprivate mutating func encodeIfPresent<T: Encodable>(_ value: T?, _ name: String) throws {
        try encodeIfPresent(value, forKey: DynamicCodingKey(name))
    }

    fileprivate mutating func encode<T: Encodable>(_ value: T, _ name: String) throws {
        try encode(value, forKey: DynamicCodingKey(name))
    }

    /// Write preserved fields back. A name that has since become a real field is skipped, so a
    /// stale `extra` can never shadow the declared value.
    fileprivate mutating func encodeExtra(
        _ extra: [String: JSONValue],
        besides known: Set<String>
    ) throws {
        for name in extra.keys.sorted() where !known.contains(name) {
            try encode(extra[name]!, forKey: DynamicCodingKey(name))
        }
    }
}

/// A `String`-backed vocabulary that accepts terms it has never heard of.
///
/// Conforming types get `Codable` that round-trips an unknown term unchanged, so publishing a new
/// case does not invalidate documents already in the wild — in either direction.
public protocol OpenVocabulary: RawRepresentable, Codable, Hashable where RawValue == String {
    /// The case an unrecognised term decodes into. Must preserve `raw` exactly.
    static func unknownCase(_ raw: String) -> Self

    /// True when this term came from a writer newer than this build.
    ///
    /// Each type answers with a `switch` rather than inheriting a default. `RawRepresentable`
    /// supplies an `==` that compares raw strings, which makes `.unknown("paragraph")` equal to
    /// `.paragraph` — sound for an open vocabulary, useless for telling them apart.
    var isUnknown: Bool { get }
}

public extension OpenVocabulary {
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? Self.unknownCase(raw)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

// MARK: - Document

/// Top-level JSON document schema for rich text.
public struct RichDoc: Codable, Equatable {

    /// The schema revision this build writes.
    ///
    /// Bump only for a change an older reader genuinely cannot survive. Growth that only adds
    /// fields or vocabulary terms does not qualify — that is what `extra` and `OpenVocabulary`
    /// are for — so in practice this should move rarely, and a reader should not refuse a
    /// document merely for carrying a higher number.
    public static let currentVersion = 1

    public var version: Int
    public var blocks: [Block]
    /// Document-level fields written by a newer client, preserved so they survive a round trip.
    public var extra: [String: JSONValue]

    public init(
        version: Int = RichDoc.currentVersion,
        blocks: [Block] = [],
        extra: [String: JSONValue] = [:]
    ) {
        self.version = version
        self.blocks = blocks
        self.extra = extra
    }

    /// True when the document says it needs a newer reader than this one. Advisory: decoding still
    /// succeeds, because the two rules above are what actually keep it readable.
    public var isFromNewerSchema: Bool { version > RichDoc.currentVersion }

    private static let known: Set<String> = ["version", "blocks"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        version = try c.decodeIfPresent(Int.self, "version") ?? RichDoc.currentVersion
        blocks = try c.decodeIfPresent([Block].self, "blocks") ?? []
        extra = c.extraFields(besides: RichDoc.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(version, "version")
        try c.encode(blocks, "blocks")
        try c.encodeExtra(extra, besides: RichDoc.known)
    }
}

// MARK: - Block

public struct Block: Codable, Equatable {
    public var id: String
    public var type: BlockType
    public var level: Int?            // for headings
    public var list: ListType?        // for lists
    public var align: TextAlignment?  // paragraph alignment
    public var inlines: [Inline]
    /// Block-level fields written by a newer client — indents, spacing, column spans, table
    /// geometry — preserved verbatim so this reader does not delete them on save.
    public var extra: [String: JSONValue]

    public init(
        id: String = UUID().uuidString,
        type: BlockType = .paragraph,
        level: Int? = nil,
        list: ListType? = nil,
        align: TextAlignment? = nil,
        inlines: [Inline] = [],
        extra: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.type = type
        self.level = level
        self.list = list
        self.align = align
        self.inlines = inlines
        self.extra = extra
    }

    private static let known: Set<String> = ["id", "type", "level", "list", "align", "inlines"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        id = try c.decodeIfPresent(String.self, "id") ?? UUID().uuidString
        type = try c.decodeIfPresent(BlockType.self, "type") ?? .paragraph
        level = try c.decodeIfPresent(Int.self, "level")
        list = try c.decodeIfPresent(ListType.self, "list")
        align = try c.decodeIfPresent(TextAlignment.self, "align")
        inlines = try c.decodeIfPresent([Inline].self, "inlines") ?? []
        extra = c.extraFields(besides: Block.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(id, "id")
        try c.encode(type, "type")
        try c.encodeIfPresent(level, "level")
        try c.encodeIfPresent(list, "list")
        try c.encodeIfPresent(align, "align")
        try c.encode(inlines, "inlines")
        try c.encodeExtra(extra, besides: Block.known)
    }
}

// MARK: - Vocabularies
//
// Each of these is open: a term this build does not know decodes into `.unknown(raw)` and encodes
// back as the string it arrived as. Keep the published raw values stable.

public enum BlockType: OpenVocabulary {
    case paragraph
    case heading
    case listItem
    case codeBlock
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "paragraph": self = .paragraph
        case "heading":   self = .heading
        case "listItem":  self = .listItem
        case "codeBlock": self = .codeBlock
        default:          self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .paragraph:         return "paragraph"
        case .heading:           return "heading"
        case .listItem:          return "listItem"
        case .codeBlock:         return "codeBlock"
        case .unknown(let raw):  return raw
        }
    }

    public static func unknownCase(_ raw: String) -> BlockType { .unknown(raw) }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public enum ListType: OpenVocabulary {
    case bullet
    case numbered
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "bullet":   self = .bullet
        case "numbered": self = .numbered
        default:         self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .bullet:           return "bullet"
        case .numbered:         return "numbered"
        case .unknown(let raw): return raw
        }
    }

    public static func unknownCase(_ raw: String) -> ListType { .unknown(raw) }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public enum TextAlignment: OpenVocabulary {
    case left
    case center
    case right
    case justified
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "left":      self = .left
        case "center":    self = .center
        case "right":     self = .right
        case "justified": self = .justified
        default:          self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .left:             return "left"
        case .center:           return "center"
        case .right:            return "right"
        case .justified:        return "justified"
        case .unknown(let raw): return raw
        }
    }

    public static func unknownCase(_ raw: String) -> TextAlignment { .unknown(raw) }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

public enum ObjectKind: OpenVocabulary {
    case image
    case graph
    case equation
    /// The escape hatch for an object with no dedicated kind yet. Its shape lives in
    /// `ObjectRun.state`; jtgs uses it to carry presentation cues.
    case custom
    case unknown(String)

    public init(rawValue: String) {
        switch rawValue {
        case "image":    self = .image
        case "graph":    self = .graph
        case "equation": self = .equation
        case "custom":   self = .custom
        default:         self = .unknown(rawValue)
        }
    }

    public var rawValue: String {
        switch self {
        case .image:            return "image"
        case .graph:            return "graph"
        case .equation:         return "equation"
        case .custom:           return "custom"
        case .unknown(let raw): return raw
        }
    }

    public static func unknownCase(_ raw: String) -> ObjectKind { .unknown(raw) }

    public var isUnknown: Bool {
        if case .unknown = self { return true }
        return false
    }
}

// MARK: - Inlines

/// One run inside a block: styled text, an embedded object, or a form this build predates.
///
/// The envelope is `{"kind": …}` plus the payload under a key named for the kind. Note the one
/// place this schema is deliberately not lossless: for `text` and `object`, unrecognised fields
/// *on the envelope itself* are dropped, because the case has nowhere to put them. Inline-level
/// metadata belongs on the run — `TextRun.extra` and `ObjectRun.extra` are preserved — and a
/// wholly new inline kind is preserved entire by `.unknown`.
public enum Inline: Codable, Equatable {
    case text(TextRun)
    case object(ObjectRun)
    /// An inline form with no case here yet — a later `kind` such as a footnote or citation
    /// reference. Everything but `kind` is kept verbatim so the run survives a round trip.
    case unknown(kind: String, payload: [String: JSONValue])

    public enum CodingKeys: String, CodingKey {
        case kind
        case text
        case object
    }

    /// The envelope's discriminator, whatever it was.
    public var kind: String {
        switch self {
        case .text:                  return "text"
        case .object:                return "object"
        case .unknown(let kind, _):  return kind
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        let kind = try c.decodeIfPresent(String.self, "kind") ?? ""

        // Fall through to `.unknown` rather than throwing if the payload is missing or the wrong
        // shape: a malformed run costs its own appearance, never the document around it.
        if kind == "text", let run = try? c.decode(TextRun.self, forKey: DynamicCodingKey("text")) {
            self = .text(run)
            return
        }
        if kind == "object", let run = try? c.decode(ObjectRun.self, forKey: DynamicCodingKey("object")) {
            self = .object(run)
            return
        }
        self = .unknown(kind: kind, payload: c.extraFields(besides: ["kind"]))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        switch self {
        case .text(let run):
            try c.encode("text", "kind")
            try c.encode(run, "text")
        case .object(let run):
            try c.encode("object", "kind")
            try c.encode(run, "object")
        case .unknown(let kind, let payload):
            try c.encode(kind, "kind")
            try c.encodeExtra(payload, besides: ["kind"])
        }
    }
}

public struct TextRun: Codable, Equatable {
    public var text: String
    public var attrs: Attributes
    public var extra: [String: JSONValue]

    public init(text: String, attrs: Attributes = Attributes(), extra: [String: JSONValue] = [:]) {
        self.text = text
        self.attrs = attrs
        self.extra = extra
    }

    private static let known: Set<String> = ["text", "attrs"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        text = try c.decodeIfPresent(String.self, "text") ?? ""
        attrs = try c.decodeIfPresent(Attributes.self, "attrs") ?? Attributes()
        extra = c.extraFields(besides: TextRun.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(text, "text")
        try c.encode(attrs, "attrs")
        try c.encodeExtra(extra, besides: TextRun.known)
    }
}

// Inline object node (image/graph/equation/custom, and whatever comes next)
public struct ObjectRun: Codable, Equatable {
    public var id: String                   // stable id
    public var kind: ObjectKind             // image/graph/equation/custom, or an unknown term
    public var size: ObjectSize?            // optional layout hints
    public var alt: String?                 // accessibility description
    public var state: [String: JSONValue]?  // free-form JSON state for live objects
    public var assetRef: String?            // for images or external assets
    /// Fields written by a newer client — chart specs, 3D transforms, table geometry — preserved
    /// so an older reader hands the object back intact.
    public var extra: [String: JSONValue]

    public init(
        id: String = UUID().uuidString,
        kind: ObjectKind,
        size: ObjectSize? = nil,
        alt: String? = nil,
        state: [String: JSONValue]? = nil,
        assetRef: String? = nil,
        extra: [String: JSONValue] = [:]
    ) {
        self.id = id
        self.kind = kind
        self.size = size
        self.alt = alt
        self.state = state
        self.assetRef = assetRef
        self.extra = extra
    }

    private static let known: Set<String> = ["id", "kind", "size", "alt", "state", "assetRef"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        id = try c.decodeIfPresent(String.self, "id") ?? UUID().uuidString
        kind = try c.decodeIfPresent(ObjectKind.self, "kind") ?? .custom
        size = try c.decodeIfPresent(ObjectSize.self, "size")
        alt = try c.decodeIfPresent(String.self, "alt")
        state = try c.decodeIfPresent([String: JSONValue].self, "state")
        assetRef = try c.decodeIfPresent(String.self, "assetRef")
        extra = c.extraFields(besides: ObjectRun.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encode(id, "id")
        try c.encode(kind, "kind")
        try c.encodeIfPresent(size, "size")
        try c.encodeIfPresent(alt, "alt")
        try c.encodeIfPresent(state, "state")
        try c.encodeIfPresent(assetRef, "assetRef")
        try c.encodeExtra(extra, besides: ObjectRun.known)
    }
}

public struct ObjectSize: Codable, Equatable {
    public var width: Double?
    public var height: Double?
    /// A third dimension, page-relative units, or whatever a later client measures with —
    /// preserved rather than discarded.
    public var extra: [String: JSONValue]

    public init(width: Double? = nil, height: Double? = nil, extra: [String: JSONValue] = [:]) {
        self.width = width
        self.height = height
        self.extra = extra
    }

    private static let known: Set<String> = ["width", "height"]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        width = try c.decodeIfPresent(Double.self, "width")
        height = try c.decodeIfPresent(Double.self, "height")
        extra = c.extraFields(besides: ObjectSize.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encodeIfPresent(width, "width")
        try c.encodeIfPresent(height, "height")
        try c.encodeExtra(extra, besides: ObjectSize.known)
    }
}

// MARK: - Attributes

/// Supported text attributes for a run.
///
/// This is the surface RTF's character formatting will grow into — superscript, tracking, small
/// caps and the rest. Each of those is a new optional field, which every existing reader already
/// tolerates; `extra` is what stops an older one deleting them on the way back out.
public struct Attributes: Codable, Equatable {
    public var bold: Bool?
    public var italic: Bool?
    public var underline: Bool?
    public var strikethrough: Bool?
    public var foreground: String?   // hex RGBA, e.g., #RRGGBBAA
    public var background: String?   // hex RGBA
    public var fontFamily: String?
    public var fontSize: Double?
    public var link: String?

    // Entity tagging (Layer-2 thesis carrier). A range typed as concept/location/variable.
    // Raw `EntityKind` (Common/Models/EntityKind.swift): "concept" | "location" | "variable" |
    // "slide". Kept as a String, not the enum, so a kind this build does not know survives.
    public var entityType: String?
    // Payload for the tagged span: a qid for a concept, a `VariableManifest` for a variable,
    // a `SlideManifest` for a slide.
    public var entityPayload: JSONValue?

    /// Character formatting written by a newer client, preserved verbatim.
    public var extra: [String: JSONValue]

    public init(
        bold: Bool? = nil,
        italic: Bool? = nil,
        underline: Bool? = nil,
        strikethrough: Bool? = nil,
        foreground: String? = nil,
        background: String? = nil,
        fontFamily: String? = nil,
        fontSize: Double? = nil,
        link: String? = nil,
        entityType: String? = nil,
        entityPayload: JSONValue? = nil,
        extra: [String: JSONValue] = [:]
    ) {
        self.bold = bold
        self.italic = italic
        self.underline = underline
        self.strikethrough = strikethrough
        self.foreground = foreground
        self.background = background
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.link = link
        self.entityType = entityType
        self.entityPayload = entityPayload
        self.extra = extra
    }

    private static let known: Set<String> = [
        "bold", "italic", "underline", "strikethrough", "foreground", "background",
        "fontFamily", "fontSize", "link", "entityType", "entityPayload",
    ]

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: DynamicCodingKey.self)
        bold = try c.decodeIfPresent(Bool.self, "bold")
        italic = try c.decodeIfPresent(Bool.self, "italic")
        underline = try c.decodeIfPresent(Bool.self, "underline")
        strikethrough = try c.decodeIfPresent(Bool.self, "strikethrough")
        foreground = try c.decodeIfPresent(String.self, "foreground")
        background = try c.decodeIfPresent(String.self, "background")
        fontFamily = try c.decodeIfPresent(String.self, "fontFamily")
        fontSize = try c.decodeIfPresent(Double.self, "fontSize")
        link = try c.decodeIfPresent(String.self, "link")
        entityType = try c.decodeIfPresent(String.self, "entityType")
        entityPayload = try c.decodeIfPresent(JSONValue.self, "entityPayload")
        extra = c.extraFields(besides: Attributes.known)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: DynamicCodingKey.self)
        try c.encodeIfPresent(bold, "bold")
        try c.encodeIfPresent(italic, "italic")
        try c.encodeIfPresent(underline, "underline")
        try c.encodeIfPresent(strikethrough, "strikethrough")
        try c.encodeIfPresent(foreground, "foreground")
        try c.encodeIfPresent(background, "background")
        try c.encodeIfPresent(fontFamily, "fontFamily")
        try c.encodeIfPresent(fontSize, "fontSize")
        try c.encodeIfPresent(link, "link")
        try c.encodeIfPresent(entityType, "entityType")
        try c.encodeIfPresent(entityPayload, "entityPayload")
        try c.encodeExtra(extra, besides: Attributes.known)
    }
}

// MARK: - JSONValue

// A minimal JSON value type for arbitrary state payloads.
public enum JSONValue: Codable, Equatable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case object([String: JSONValue])
    case array([JSONValue])
    case null

    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null; return }
        // Bool before Double: JSONDecoder will happily read `true` as 1.
        if let b = try? c.decode(Bool.self) { self = .bool(b); return }
        if let s = try? c.decode(String.self) { self = .string(s); return }
        if let n = try? c.decode(Double.self) { self = .number(n); return }
        if let o = try? c.decode([String: JSONValue].self) { self = .object(o); return }
        if let a = try? c.decode([JSONValue].self) { self = .array(a); return }
        throw DecodingError.typeMismatch(JSONValue.self, .init(codingPath: decoder.codingPath, debugDescription: "Unsupported JSONValue"))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let s): try c.encode(s)
        case .number(let n): try c.encode(n)
        case .bool(let b): try c.encode(b)
        case .object(let o): try c.encode(o)
        case .array(let a): try c.encode(a)
        case .null: try c.encodeNil()
        }
    }
}

// Bridge between JSONValue and any Codable payload (e.g. VariableManifest for a variable,
// a qid string for a concept). Lets a carrier stash a typed manifest in TextRun.attrs.entityPayload
// and read it back. Layer-2 thesis carrier — see VARIABLE_OBJECT_KIND.md.
public extension JSONValue {
    /// Wrap any Encodable as a JSONValue. Returns nil if it can't round-trip through JSON.
    init?<T: Encodable>(encoding value: T) {
        guard let data = try? JSONEncoder().encode(value),
              let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            return nil
        }
        self = decoded
    }

    /// Decode this JSONValue into a concrete Decodable type. Returns nil on mismatch.
    func decoded<T: Decodable>(as type: T.Type) -> T? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
