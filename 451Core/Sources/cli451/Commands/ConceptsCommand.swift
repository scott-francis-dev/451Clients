import ArgumentParser
import Core451
import Foundation

/// Run the concept tagger over real prose and show what it found.
///
/// This exists to be looked at before any of it is drawn. The two things that most shaped the
/// design — that `bishop` is a chess piece *and* a cleric, and that dropping leaves silently
/// un-ambiguates `mercury` — were both found by reading actual output rather than reasoning about
/// it, and a paragraph of real writing is the cheapest way to find the next one.
struct ConceptsCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "concepts",
        abstract: "Tag prose against the bundled Wikidata concept pack",
        discussion: """
        Reads a file, or stdin when no path is given.

          451 concepts draft.txt
          pbpaste | 451 concepts
          451 concepts draft.txt --ambiguous-only
          451 concepts draft.txt --live        # replay it keystroke by keystroke

        Without --pack it looks for the pack bundled with this build. Build one with
        packbuild on the corpus machine, or fetch it with Scripts/fetch-concept-pack.sh.
        """
    )

    @Argument(help: "File to read. Omit to read stdin.")
    var path: String?

    @Option(name: .long, help: "Concept pack to use, instead of the bundled one")
    var pack: String?

    @Flag(name: .long, help: "Show only spans with genuinely competing senses")
    var ambiguousOnly: Bool = false

    @Flag(name: .long, help: "Replay the text character by character through LiveConceptTagger")
    var live: Bool = false

    @Flag(name: .long, help: "Show each match's ancestry")
    var ancestry: Bool = false

    @Option(name: .long, help: "Drop candidates below this confidence")
    var minConfidence: Double = 0

    mutating func run() throws {
        let store = try openStore()
        let meta = store.metadata()
        let text = try readInput()

        FileHandle.standardError.write(Data("""
            pack: \(meta["concepts"] ?? "?") concepts, \(meta["subset"] ?? "?"), built \(meta["built_at"] ?? "?")
            text: \(text.count) characters

            """.utf8))

        let tagger = ConceptTagger(store: store, options: .init(minimumConfidence: minConfidence))

        if live {
            try replay(text, tagger: tagger, store: store)
            return
        }

        let started = Date()
        let matches = tagger.tag(text)
        let tagged = Date().timeIntervalSince(started)

        let decorations = store.decorations(for: matches)
        report(matches: matches, decorations: decorations, store: store, text: text)

        let contested = decorations.filter(\.wantsAttention).count
        FileHandle.standardError.write(Data(String(
            format: "\n%d matches, %d contested, tagged in %.1f ms (%.0f µs/word)\n",
            matches.count, contested, tagged * 1000,
            tagged * 1e6 / Double(max(text.split(separator: " ").count, 1))
        ).utf8))
    }

    // MARK: Output

    private func report(
        matches: [ConceptMatch],
        decorations: [ConceptDecoration],
        store: ConceptStore,
        text: String
    ) {
        for (match, decoration) in zip(matches, decorations) {
            if ambiguousOnly && !decoration.wantsAttention { continue }

            let marker: String
            switch decoration.state {
            case .provisional:            marker = "·"
            case .contested(let n):       marker = "?\(n)"
            case .confirmed:              marker = "*"
            }

            let reading = decoration.label.map { label in
                "\(label) (\(decoration.qid ?? "?"))"
            } ?? "— competing senses —"

            print(String(format: "%-4@ %-28@ %@", marker as NSString,
                         match.surfaceForm as NSString, reading as NSString))

            // Every sense, so a wrong provisional pick is visible rather than hidden behind
            // the one reading that happened to win.
            let analysis = store.ambiguity(of: match)
            if analysis.clusters.count > 1 || analysis.clusters.first.map({ $0.candidates.count > 1 }) == true {
                for (index, cluster) in analysis.clusters.enumerated() {
                    let names = cluster.candidates.prefix(4).map { candidate in
                        store.concept(candidate.qid).map { "\($0.label) [\($0.qid)]" } ?? candidate.qid
                    }
                    let more = cluster.candidates.count > 4 ? " +\(cluster.candidates.count - 4) more" : ""
                    print("       sense \(index + 1): \(names.joined(separator: ", "))\(more)")
                }
            }

            if ancestry, let qid = decoration.qid {
                let hops = store.ancestry(of: qid)
                    .sorted { $0.value < $1.value }
                    .prefix(6)
                    .map { "\($0.value):\(store.concept($0.key)?.label ?? $0.key)" }
                print("       up: \(hops.joined(separator: " → "))")
                if let depth = store.depth(of: qid) { print("       depth: \(depth)") }
            }
        }
    }

    /// Replay through `LiveConceptTagger`, printing only what it would have shown the author.
    ///
    /// This is the thing to watch before building pins: a tag that appears and is immediately
    /// withdrawn would be a pin that flickers, and that is only visible in the sequence.
    private func replay(_ text: String, tagger: ConceptTagger, store: ConceptStore) throws {
        let liveTagger = LiveConceptTagger(tagger: tagger)
        var buffer = ""
        var events = 0

        for character in text {
            buffer.append(character)
            guard let update = liveTagger.textDidChange(buffer, cursor: buffer.utf16.count) else { continue }
            events += 1
            for match in update.appeared {
                let decoration = store.decorations(for: [match]).first
                let state = decoration.map { d -> String in
                    if case .contested(let n) = d.state { return "contested(\(n))" }
                    return d.label ?? "?"
                } ?? "?"
                print("  + \(match.surfaceForm)  → \(state)")
            }
            for match in update.withdrawn {
                print("  − \(match.surfaceForm)")
            }
            if update.wasFullRescan { print("  ⟳ rescan") }
        }

        FileHandle.standardError.write(Data(
            "\n\(events) updates over \(text.count) keystrokes, \(liveTagger.currentMatches.count) tags standing\n".utf8))
    }

    // MARK: Input

    private func openStore() throws -> SQLiteConceptStore {
        if let pack {
            return try SQLiteConceptStore(url: URL(fileURLWithPath: pack))
        }
        guard let store = SQLiteConceptStore.resolved() else {
            throw ValidationError("""
                No concept pack installed, none in this build, and no --pack given.
                Install one with ConceptPackStore.install(from:), fetch one with
                Scripts/fetch-concept-pack.sh, or build one with packbuild.
                """)
        }
        return store
    }

    private func readInput() throws -> String {
        if let path {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                throw ValidationError("cannot read \(path)")
            }
            return text
        }
        let data = FileHandle.standardInput.readDataToEndOfFile()
        guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
            throw ValidationError("no input — give a path or pipe text in")
        }
        return text
    }
}
