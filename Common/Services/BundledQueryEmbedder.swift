//
//  BundledQueryEmbedder.swift
//  Common
//
//  bge-small-en-v1.5 on this device's Neural Engine: Server451's `Embed451`, the code that embeds
//  every query the server answers, so a vector made here is the vector the server would make.
//
//  For testing, the model travels inside the app as `EmbeddingModel.bundle` (a `.bundle` so Xcode
//  copies it as it is instead of compiling the `.mlpackage` into a class). Whether it is later
//  downloaded from Hugging Face instead is open. `Scripts/bundle-embedding-model.sh` puts it in
//  place; it is not committed.
//
//  Compiled once per install into Application Support (several seconds), not per launch.
//
//  Only where Embed451 is linked, which sets `EMBED451` (thesis, the 451Core package). Signator
//  compiles `Common` too and does without it. Not `canImport`: the module is visible to every
//  target in one build folder, linked or not.
//

#if EMBED451
import Embed451
import Foundation

@available(iOS 18.0, macOS 15.0, *)
public final class BundledQueryEmbedder: QueryEmbedding {
    public static let bundleName = "EmbeddingModel"
    public static let packageName = "bge-small-en-v1.5.mlpackage"
    public static let vocabularyName = "bge-small-en-v1.5.vocab.txt"

    let embedder: QueryEmbedder
    public let model = QueryEmbedder.model
    public let pooling = QueryEmbedder.pooling
    public let dimension = QueryEmbedder.dimension
    public var loadSeconds: Double { embedder.loadSeconds }

    /// From a directory holding the package and its vocabulary.
    public init(directory: URL, compiledCache: URL) async throws {
        embedder = try await QueryEmbedder(
            package: directory.appendingPathComponent(Self.packageName),
            vocabulary: directory.appendingPathComponent(Self.vocabularyName),
            compiledCache: compiledCache)
    }

    /// The model in the app, or nil when this build doesn't carry one.
    public static func bundled(in bundle: Bundle = .main) async throws -> BundledQueryEmbedder? {
        guard let dir = bundle.url(forResource: bundleName, withExtension: "bundle") else { return nil }
        return try await BundledQueryEmbedder(directory: dir, compiledCache: try compiledCache())
    }

    /// Application Support, not Caches: iOS evicts Caches, and recompiling costs seconds.
    public static func compiledCache() throws -> URL {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        var dir = support.appendingPathComponent("451/EmbeddingModel", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }

    /// Core ML blocks; off the caller's actor.
    public func embed(_ text: String) async throws -> [Float] {
        let embedder = self.embedder
        return try await Task.detached(priority: .userInitiated) { try embedder.embed(text) }.value
    }
}
#endif
